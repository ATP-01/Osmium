import Foundation

// MARK: - Container & Instance Identity

public enum AppContainerKind: String, Codable, Sendable, Hashable, CaseIterable {
    case application
    case pluginKitPlugin
    case appGroup
    case bundle
}

public enum AppMetadataSource: String, Codable, Sendable, Hashable {
    case csStore
    case containerMetadata
    case extendedAttribute
    case liveContainerInfo
    case bundleInfoPlist
    case builtinFallback
    case directoryName
}

public enum AppInstanceOrigin: Codable, Sendable, Hashable {
    case native
    case liveContainer(
        hostID: String,
        hostDataPath: String,
        instanceName: String,
        instanceUUID: String,
        sharedGroupRoot: String?,
        isolateAppGroup: Bool
    )

    public var isLiveContainer: Bool {
        switch self {
        case .native:
            return false
        case .liveContainer:
            return true
        }
    }

    public var hostID: String {
        switch self {
        case .native:
            return "native"
        case .liveContainer(let hostID, _, _, _, _, _):
            return hostID
        }
    }

    public var instanceID: String {
        switch self {
        case .native:
            return "native"
        case .liveContainer(_, _, _, let instanceUUID, _, _):
            return instanceUUID
        }
    }

    public var liveContainerName: String? {
        switch self {
        case .native:
            return nil
        case .liveContainer(_, _, let instanceName, _, _, _):
            return instanceName
        }
    }
}

public struct ContainerFileIdentity: Codable, Sendable, Hashable {
    public let device: UInt64
    public let inode: UInt64
    public let mode: UInt32
    public let canonicalPath: String

    public init(device: UInt64, inode: UInt64, mode: UInt32, canonicalPath: String) {
        self.device = device
        self.inode = inode
        self.mode = mode
        self.canonicalPath = canonicalPath
    }
}

public struct AppInstance: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let deviceID: String
    public let hostID: String
    public let instanceID: String
    public let bundleID: String
    public let displayName: String
    public let origin: AppInstanceOrigin
    public let containerKind: AppContainerKind
    public let dataContainerPath: String
    public let bundlePath: String?
    public let appGroupPaths: [String: String]
    public let extensionPaths: [String]
    public let dataIdentity: ContainerFileIdentity?
    public let metadataSource: AppMetadataSource

    public init(
        deviceID: String = "local-device",
        bundleID: String,
        displayName: String,
        origin: AppInstanceOrigin,
        containerKind: AppContainerKind = .application,
        dataContainerPath: String,
        bundlePath: String? = nil,
        appGroupPaths: [String: String] = [:],
        extensionPaths: [String] = [],
        dataIdentity: ContainerFileIdentity? = nil,
        metadataSource: AppMetadataSource = .containerMetadata
    ) {
        let host = origin.hostID
        let instance = origin.instanceID
        self.id = Self.makeStableID(
            deviceID: deviceID,
            origin: origin,
            containerKind: containerKind,
            bundleID: bundleID,
            dataContainerPath: dataContainerPath
        )
        self.deviceID = deviceID
        self.hostID = host
        self.instanceID = instance
        self.bundleID = bundleID
        self.displayName = displayName
        self.origin = origin
        self.containerKind = containerKind
        self.dataContainerPath = dataContainerPath
        self.bundlePath = bundlePath
        self.appGroupPaths = appGroupPaths
        self.extensionPaths = extensionPaths
        self.dataIdentity = dataIdentity
        self.metadataSource = metadataSource
    }

    public var isIdentityComplete: Bool {
        !bundleID.isEmpty && dataIdentity != nil
    }

    public var isGroupContainer: Bool {
        containerKind == .appGroup
    }

    public var asset: Asset {
        Asset(
            id: "container:\(id)",
            deviceID: deviceID,
            hostID: hostID,
            instanceID: instanceID,
            kind: .container,
            logicalKey: bundleID,
            generation: 1
        )
    }

    public var protectedEntryNames: Set<String> {
        let base: Set<String> = [
            ".com.apple.mobile_container_manager.metadata.plist",
            "StoreKit",
            "SystemData"
        ]
        if origin.isLiveContainer {
            return base.union(["tmp", "LCContainerInfo.plist", "LCAppGroup"])
        }
        return base
    }

    public var standardDataSubdirectories: [String] {
        if containerKind == .appGroup {
            return ["Library/Caches", "Library/Preferences"]
        }
        if origin.isLiveContainer {
            return ["Documents", "Library/Caches", "Library/Preferences"]
        }
        return ["Documents", "Library/Caches", "Library/Preferences", "tmp"]
    }

    public static func makeStableID(
        deviceID: String,
        origin: AppInstanceOrigin,
        containerKind: AppContainerKind,
        bundleID: String,
        dataContainerPath: String
    ) -> String {
        switch origin {
        case .native:
            return "native:\(deviceID):\(containerKind.rawValue):\(bundleID):\(dataContainerPath)"
        case .liveContainer(let hostID, _, _, let instanceUUID, _, _):
            return "livecontainer:\(deviceID):\(hostID):\(instanceUUID):\(containerKind.rawValue):\(bundleID)"
        }
    }
}

public struct AppCatalogEntry: Codable, Sendable, Hashable, Identifiable {
    public var id: String { instance.id }
    public let instance: AppInstance
    public let logicalSizeBytes: UInt64
    public let allocatedSizeBytes: UInt64
    public let sizeKnown: Bool
    public let hasBackup: Bool
    public let generation: String
    public let observedAt: Date

    public init(
        instance: AppInstance,
        logicalSizeBytes: UInt64 = 0,
        allocatedSizeBytes: UInt64 = 0,
        sizeKnown: Bool = false,
        hasBackup: Bool = false,
        generation: String = "",
        observedAt: Date = Date()
    ) {
        self.instance = instance
        self.logicalSizeBytes = logicalSizeBytes
        self.allocatedSizeBytes = allocatedSizeBytes
        self.sizeKnown = sizeKnown
        self.hasBackup = hasBackup
        self.generation = generation
        self.observedAt = observedAt
    }
}

public struct AppCatalogSnapshot: Codable, Sendable, Hashable {
    public let schemaVersion: Int
    public let deviceID: String
    public let complete: Bool
    public let entries: [AppCatalogEntry]
    public let containerGeneration: String
    public let refreshedAt: Date
    public var refreshNeeded: Bool

    public init(
        schemaVersion: Int = 1,
        deviceID: String,
        complete: Bool,
        entries: [AppCatalogEntry],
        containerGeneration: String = "",
        refreshedAt: Date = Date(),
        refreshNeeded: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.deviceID = deviceID
        self.complete = complete
        self.entries = entries
        self.containerGeneration = containerGeneration
        self.refreshedAt = refreshedAt
        self.refreshNeeded = refreshNeeded
    }
}

// MARK: - Backup & Restore Models

public enum BackupSourceFormat: Codable, Sendable, Hashable {
    case osmiumNative
    case appsManagerADBK
    case iconTweakFolder(timestamp: String)
    case iconTweak2Archive
    case iconTweak2Folder
    case genericZip
    case directory

    public var isImportedFormat: Bool {
        switch self {
        case .osmiumNative:
            return false
        case .appsManagerADBK, .iconTweakFolder, .iconTweak2Archive, .iconTweak2Folder, .genericZip, .directory:
            return true
        }
    }
}

public enum BackupMergeSemantics: String, Codable, Sendable, Hashable, CaseIterable {
    /// Overlays backed-up files without deleting extra existing files or absent parts.
    case preserveExtra
    /// Replaces only the parts present in the backup; leaves absent parts untouched.
    case replaceParts
    /// Exact restore: replaces present parts and purges absent parts (for full backups), while preserving protected container entries.
    case exactRestore
}

public struct AppBackupManifest: Codable, Sendable, Hashable {
    public let format: Int
    public let complete: Bool
    public let bundleID: String
    public let instanceID: String?
    public let originKind: String?
    public let created: Date
    public let reason: String?
    public let sequence: Int?
    public let name: String?
    public let kind: String?
    public let parts: [String]
    public let partHashes: [String: String]?
    public let takenWhileChanging: Bool
    /// Stage 66: special files (FIFO/socket/device) in
    /// the live tree the copy cannot carry. Nil on
    /// legacy/foreign manifests (unknown); a created
    /// backup records the count so completeness is
    /// honest without refusing safety backups over
    /// runtime artifacts.
    public let skippedSpecialFiles: Int?

    public init(
        format: Int = 1,
        complete: Bool = true,
        bundleID: String,
        instanceID: String? = nil,
        originKind: String? = nil,
        created: Date = Date(),
        reason: String? = nil,
        sequence: Int? = 1,
        name: String? = nil,
        kind: String? = nil,
        parts: [String],
        partHashes: [String: String]? = nil,
        takenWhileChanging: Bool = false,
        skippedSpecialFiles: Int? = nil
    ) {
        self.format = format
        self.complete = complete
        self.bundleID = bundleID
        self.instanceID = instanceID
        self.originKind = originKind
        self.created = created
        self.reason = reason
        self.sequence = sequence
        self.name = name
        self.kind = kind
        self.parts = parts
        self.partHashes = partHashes
        self.takenWhileChanging = takenWhileChanging
        self.skippedSpecialFiles = skippedSpecialFiles
    }

    public var isGroupBackup: Bool {
        kind == "AppGroup"
    }

    public var purgesMissingPartsByDefault: Bool {
        reason != "Imported"
    }
}

public struct ImportedBackupDescriptor: Codable, Sendable, Hashable {
    public let format: BackupSourceFormat
    public let sourcePath: String
    public let bundleID: String
    public let declaredBundleIDs: [String]
    public let displayName: String
    public let createdAt: Date?
    public let version: String?
    public let groups: [String]
    public let hasKeychain: Bool
    public let parts: [String]
    public let topLevelPreferenceMappings: [String: String]
    public let ignoredEntries: [String]
    public let defaultMergeSemantics: BackupMergeSemantics

    public init(
        format: BackupSourceFormat,
        sourcePath: String,
        bundleID: String,
        declaredBundleIDs: [String] = [],
        displayName: String,
        createdAt: Date? = nil,
        version: String? = nil,
        groups: [String] = [],
        hasKeychain: Bool = false,
        parts: [String] = [],
        topLevelPreferenceMappings: [String: String] = [:],
        ignoredEntries: [String] = [],
        defaultMergeSemantics: BackupMergeSemantics = .preserveExtra
    ) {
        self.format = format
        self.sourcePath = sourcePath
        self.bundleID = bundleID
        self.declaredBundleIDs = declaredBundleIDs.isEmpty ? [bundleID] : declaredBundleIDs
        self.displayName = displayName
        self.createdAt = createdAt
        self.version = version
        self.groups = groups
        self.hasKeychain = hasKeychain
        self.parts = parts
        self.topLevelPreferenceMappings = topLevelPreferenceMappings
        self.ignoredEntries = ignoredEntries
        self.defaultMergeSemantics = defaultMergeSemantics
    }
}

public struct StagedBackupPayload: Sendable, Hashable {
    public let descriptor: ImportedBackupDescriptor
    public let stagingRootURL: URL
    public let dataPartRootURL: URL
    public let restoredParts: [String]
    public let groupStagingRoots: [String: URL]
    public let partHashes: [String: String]
    public let partListings: [String: [String: String]]
    /// Stage 48: per-group staged listings so a restored
    /// group can be reread-verified like a part.
    public let groupListings: [String: [String: String]]
    public let skippedSymlinks: Int
    public let warnings: [String]

    public init(
        descriptor: ImportedBackupDescriptor,
        stagingRootURL: URL,
        dataPartRootURL: URL,
        restoredParts: [String],
        groupStagingRoots: [String: URL],
        partHashes: [String: String],
        partListings: [String: [String: String]],
        groupListings: [String: [String: String]] = [:],
        skippedSymlinks: Int = 0,
        warnings: [String] = []
    ) {
        self.descriptor = descriptor
        self.stagingRootURL = stagingRootURL
        self.dataPartRootURL = dataPartRootURL
        self.restoredParts = restoredParts
        self.groupStagingRoots = groupStagingRoots
        self.partHashes = partHashes
        self.partListings = partListings
        self.groupListings = groupListings
        self.skippedSymlinks = skippedSymlinks
        self.warnings = warnings
    }
}

public struct BackupDiffSummary: Codable, Sendable, Hashable {
    public let added: [String]
    public let modified: [String]
    public let removed: [String]
    public let unreadable: [String]

    public init(
        added: [String] = [],
        modified: [String] = [],
        removed: [String] = [],
        unreadable: [String] = []
    ) {
        self.added = added
        self.modified = modified
        self.removed = removed
        self.unreadable = unreadable
    }

    public var totalChangedCount: Int {
        added.count + modified.count + removed.count
    }

    public func preview(limit: Int = 300) -> BackupDiffSummary {
        BackupDiffSummary(
            added: Array(added.prefix(limit)),
            modified: Array(modified.prefix(limit)),
            removed: Array(removed.prefix(limit)),
            unreadable: Array(unreadable.prefix(limit))
        )
    }
}

public enum AppRestoreJournalState: String, Codable, Sendable, Hashable {
    case active = "Active"
    case committed = "Committed"
    case unknown = "Unknown"
}

public enum AppRestoreJournalFate: String, Codable, Sendable, Hashable {
    case recover
    case setAside
    case closeNoContainer
    case closeNoSafety
}

public enum AppRestoreCommitOutcome: String, Codable, Sendable, Hashable {
    case done
    case keepAll
    case rollBack
}

public struct AppRestoreJournal: Codable, Sendable, Hashable {
    public let format: Int
    public let transactionID: UUID
    public let taskID: UUID
    public var state: AppRestoreJournalState
    public let bundleID: String
    public let instanceID: String
    public let assetID: String
    public let containerPath: String
    public let backupPath: String
    public let safetyBackupPath: String
    public let containerDevice: UInt64
    public let containerInode: UInt64
    public let isGroup: Bool
    public let isLiveContainer: Bool
    public let groupSafetyPaths: [String: String]
    public let groupTargetPaths: [String: String]
    /// Stage 67: specials the raw group safety copies
    /// could not carry. The group copies have no
    /// manifest, so without this the count died with
    /// the process and interrupted-restore recovery
    /// reported a clean recovery over their loss.
    /// Nil on legacy journals (unknown).
    public let groupSafetySkippedSpecialFiles: Int?
    public let startedAt: Date
    public var updatedAt: Date

    public init(
        format: Int = 2,
        transactionID: UUID = UUID(),
        taskID: UUID = UUID(),
        state: AppRestoreJournalState = .active,
        bundleID: String,
        instanceID: String,
        assetID: String,
        containerPath: String,
        backupPath: String,
        safetyBackupPath: String,
        containerDevice: UInt64,
        containerInode: UInt64,
        isGroup: Bool = false,
        isLiveContainer: Bool = false,
        groupSafetyPaths: [String: String] = [:],
        groupTargetPaths: [String: String] = [:],
        groupSafetySkippedSpecialFiles: Int? = nil,
        startedAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.format = format
        self.transactionID = transactionID
        self.taskID = taskID
        self.state = state
        self.bundleID = bundleID
        self.instanceID = instanceID
        self.assetID = assetID
        self.containerPath = containerPath
        self.backupPath = backupPath
        self.safetyBackupPath = safetyBackupPath
        self.containerDevice = containerDevice
        self.containerInode = containerInode
        self.isGroup = isGroup
        self.isLiveContainer = isLiveContainer
        self.groupSafetyPaths = groupSafetyPaths
        self.groupTargetPaths = groupTargetPaths
        self.groupSafetySkippedSpecialFiles =
            groupSafetySkippedSpecialFiles
        self.startedAt = startedAt
        self.updatedAt = updatedAt
    }

    public static func evaluateFate(
        fieldsValid: Bool,
        containerGone: Bool,
        safetyMissing: Bool
    ) -> AppRestoreJournalFate {
        if !fieldsValid { return .setAside }
        if containerGone { return .closeNoContainer }
        if safetyMissing { return .closeNoSafety }
        return .recover
    }

    public static func evaluateCommitOutcome(committed: Bool, published: Bool) -> AppRestoreCommitOutcome {
        if committed { return .done }
        return published ? .keepAll : .rollBack
    }
}

public struct AppRestorePlan: Sendable, Hashable {
    public let id: UUID
    public let target: AppInstance
    public let backupSourcePath: String
    public let format: BackupSourceFormat
    public let mergeSemantics: BackupMergeSemantics
    public let partsToRestore: [String]
    public let partsToPurge: [String]
    public let protectedEntries: Set<String>
    public let groupsToRestore: [String]
    /// Descriptor groups with no target path (stage 43):
    /// named in the plan and carried to the result so the
    /// restore reads partial, never fully verified without
    /// them; explicitly requested groups throw at plan time
    /// instead of landing here.
    public let droppedGroups: [String]
    /// Staging warnings the plan-diff staging produced
    /// (stage 60: entries pruned outside the descriptor
    /// scope, keychain omission) — named in the plan
    /// surface, not only after the restore commits.
    public let warnings: [String]
    public let expectedDiff: BackupDiffSummary?
    public let keepSafetyBackupAfterSuccess: Bool
    public let tolerateChangingSource: Bool

    public init(
        id: UUID = UUID(),
        target: AppInstance,
        backupSourcePath: String,
        format: BackupSourceFormat,
        mergeSemantics: BackupMergeSemantics,
        partsToRestore: [String],
        partsToPurge: [String],
        protectedEntries: Set<String>,
        groupsToRestore: [String] = [],
        droppedGroups: [String] = [],
        warnings: [String] = [],
        expectedDiff: BackupDiffSummary? = nil,
        keepSafetyBackupAfterSuccess: Bool = true,
        tolerateChangingSource: Bool = false
    ) {
        self.id = id
        self.target = target
        self.backupSourcePath = backupSourcePath
        self.format = format
        self.mergeSemantics = mergeSemantics
        self.partsToRestore = partsToRestore
        self.partsToPurge = partsToPurge
        self.protectedEntries = protectedEntries
        self.groupsToRestore = groupsToRestore
        self.droppedGroups = droppedGroups
        self.warnings = warnings
        self.expectedDiff = expectedDiff
        self.keepSafetyBackupAfterSuccess = keepSafetyBackupAfterSuccess
        self.tolerateChangingSource = tolerateChangingSource
    }
}

public struct AppRestoreExecutionResult: Sendable, Hashable {
    public let transactionID: UUID
    public let restoredParts: [String]
    public let purgedParts: [String]
    public let restoredGroups: [String]
    public let safetyBackupPath: String?
    public let safetyBackupKept: Bool
    public let preRestoreVersionID: UUID?
    public let committedVersionID: UUID?
    public let rolledBack: Bool
    public let journalCleared: Bool
    public let warnings: [String]
    public let droppedGroups: [String]

    public init(
        transactionID: UUID,
        restoredParts: [String],
        purgedParts: [String],
        restoredGroups: [String] = [],
        safetyBackupPath: String?,
        safetyBackupKept: Bool,
        preRestoreVersionID: UUID? = nil,
        committedVersionID: UUID? = nil,
        rolledBack: Bool,
        journalCleared: Bool,
        warnings: [String] = [],
        droppedGroups: [String] = []
    ) {
        self.transactionID = transactionID
        self.restoredParts = restoredParts
        self.purgedParts = purgedParts
        self.restoredGroups = restoredGroups
        self.safetyBackupPath = safetyBackupPath
        self.safetyBackupKept = safetyBackupKept
        self.preRestoreVersionID = preRestoreVersionID
        self.committedVersionID = committedVersionID
        self.rolledBack = rolledBack
        self.journalCleared = journalCleared
        self.warnings = warnings
        self.droppedGroups = droppedGroups
    }
}

public struct InterruptedRestoreRecoveryResult: Sendable, Hashable {
    public let foundJournal: Bool
    public let fate: AppRestoreJournalFate?
    public let recovered: Bool
    public let bundleID: String?
    public let instanceID: String?
    public let safetyBackupPath: String?
    public let setAsideJournalPath: String?
    public let journalCleared: Bool
    public let message: String

    public init(
        foundJournal: Bool,
        fate: AppRestoreJournalFate? = nil,
        recovered: Bool = false,
        bundleID: String? = nil,
        instanceID: String? = nil,
        safetyBackupPath: String? = nil,
        setAsideJournalPath: String? = nil,
        journalCleared: Bool = true,
        message: String
    ) {
        self.foundJournal = foundJournal
        self.fate = fate
        self.recovered = recovered
        self.bundleID = bundleID
        self.instanceID = instanceID
        self.safetyBackupPath = safetyBackupPath
        self.setAsideJournalPath = setAsideJournalPath
        self.journalCleared = journalCleared
        self.message = message
    }
}

// MARK: - Cache Scanner & Cleaner Models

public enum CacheTargetKind: String, Codable, Sendable, Hashable {
    case appCacheAndTemp
    case customDirectory
    case customFile
    case crashLogs
}

public struct CacheTargetSnapshot: Codable, Sendable, Hashable {
    public let path: String
    public let relativePath: String?
    public let existed: Bool
    public let identityKnown: Bool
    public let device: UInt64
    public let inode: UInt64
    public let fileTypeMode: UInt32

    public init(
        path: String,
        relativePath: String?,
        existed: Bool,
        identityKnown: Bool,
        device: UInt64,
        inode: UInt64,
        fileTypeMode: UInt32
    ) {
        self.path = path
        self.relativePath = relativePath
        self.existed = existed
        self.identityKnown = identityKnown
        self.device = device
        self.inode = inode
        self.fileTypeMode = fileTypeMode
    }
}

public struct CacheCustomTarget: Codable, Sendable, Hashable {
    public let bundleID: String
    public let instanceID: String?
    public let appName: String
    public let containerPath: String
    public let relativePath: String
    public let isFile: Bool
    public let autoSelect: Bool

    public init(
        bundleID: String,
        instanceID: String? = nil,
        appName: String,
        containerPath: String,
        relativePath: String,
        isFile: Bool = false,
        autoSelect: Bool = false
    ) {
        self.bundleID = bundleID
        self.instanceID = instanceID
        self.appName = appName
        self.containerPath = containerPath
        self.relativePath = relativePath
        self.isFile = isFile
        self.autoSelect = autoSelect
    }
}

public struct CacheExclusionPolicy: Codable, Sendable, Hashable {
    public var excludedBundleIDs: Set<String>
    public var excludedInstanceIDs: Set<String>
    public var protectedPathPrefixes: Set<String>

    public init(
        excludedBundleIDs: Set<String> = [],
        excludedInstanceIDs: Set<String> = [],
        protectedPathPrefixes: Set<String> = []
    ) {
        self.excludedBundleIDs = excludedBundleIDs
        self.excludedInstanceIDs = excludedInstanceIDs
        self.protectedPathPrefixes = protectedPathPrefixes
    }

    public func isExcluded(bundleID: String?, instanceID: String?, path: String?) -> Bool {
        // Stage 30: bundle IDs and APFS paths are
        // case-insensitive in practice; a case-variant spelling
        // of an excluded bundle / protected prefix is the same
        // target, not a way around the exclusion. Over-excluding
        // on a case-sensitive volume is the safe direction.
        if let bundleID,
           excludedBundleIDs.contains(where: {
               $0.lowercased() == bundleID.lowercased()
           }) {
            return true
        }
        // Instance IDs embed the bundle spelling and the
        // container path (stage 42), so they fold like the
        // bundle check above: an excluded instance whose
        // metadata spelling changed case is the same
        // container, not a cleanable one.
        if let instanceID,
           excludedInstanceIDs.contains(where: {
               $0.lowercased() == instanceID.lowercased()
           }) {
            return true
        }
        if let path {
            let normalized = Self.normalizePath(path)
            for prefix in protectedPathPrefixes {
                let normPrefix = Self.normalizePath(prefix)
                if normalized == normPrefix || normalized.hasPrefix(normPrefix + "/") {
                    return true
                }
            }
        }
        return false
    }

    /// Reverse direction of the protected-prefix check: a
    /// protected path *under* `path`. Purging `path`'s contents
    /// would delete the protected subtree inside it, so a clean
    /// target that merely contains a protected prefix is just
    /// as excluded as one inside it. Same normalization and
    /// case folding as `isExcluded`.
    public func containsProtectedPath(under path: String) -> Bool {
        let normalized = Self.normalizePath(path)
        let ancestorPrefix = normalized == "/" ? "/" : normalized + "/"
        return protectedPathPrefixes.contains {
            Self.normalizePath($0).hasPrefix(ancestorPrefix)
        }
    }

    private static func normalizePath(_ path: String) -> String {
        var result = (path as NSString).standardizingPath
        if result.hasPrefix("/var/") {
            result = "/private" + result
        }
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result.lowercased()
    }
}

public struct CacheScanEntry: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let kind: CacheTargetKind
    public let instanceID: String?
    public let bundleID: String?
    public let displayName: String
    public let containerPath: String?
    public let containerIdentity: ContainerFileIdentity?
    public let targetSnapshots: [CacheTargetSnapshot]
    public let cacheLogicalBytes: UInt64
    public let cacheAllocatedBytes: UInt64
    public let tempLogicalBytes: UInt64
    public let tempAllocatedBytes: UInt64
    public let cacheKnown: Bool
    public let tempKnown: Bool
    public let limited: Bool
    public let excluded: Bool
    public let selectedByDefault: Bool
    public let customRelativePath: String?
    public let customIsFile: Bool
    public let customAutoSelect: Bool
    public let hardLinkDuplicatesSkipped: Int
    /// False only for UUID-fallback unknown containers
    /// (metadataSource .directoryName): measured and shown,
    /// but clean hard-skips them regardless of `limited`
    /// or exclusion state (0.3.7 audit G1/A5).
    public let identityVerified: Bool

    public init(
        id: String,
        kind: CacheTargetKind,
        instanceID: String?,
        bundleID: String?,
        displayName: String,
        containerPath: String?,
        containerIdentity: ContainerFileIdentity?,
        targetSnapshots: [CacheTargetSnapshot],
        cacheLogicalBytes: UInt64,
        cacheAllocatedBytes: UInt64,
        tempLogicalBytes: UInt64,
        tempAllocatedBytes: UInt64,
        cacheKnown: Bool,
        tempKnown: Bool,
        limited: Bool,
        excluded: Bool,
        selectedByDefault: Bool,
        customRelativePath: String? = nil,
        customIsFile: Bool = false,
        customAutoSelect: Bool = false,
        hardLinkDuplicatesSkipped: Int = 0,
        identityVerified: Bool = true
    ) {
        self.id = id
        self.kind = kind
        self.instanceID = instanceID
        self.bundleID = bundleID
        self.displayName = displayName
        self.containerPath = containerPath
        self.containerIdentity = containerIdentity
        self.targetSnapshots = targetSnapshots
        self.cacheLogicalBytes = cacheLogicalBytes
        self.cacheAllocatedBytes = cacheAllocatedBytes
        self.tempLogicalBytes = tempLogicalBytes
        self.tempAllocatedBytes = tempAllocatedBytes
        self.cacheKnown = cacheKnown
        self.tempKnown = tempKnown
        self.limited = limited
        self.excluded = excluded
        self.selectedByDefault = selectedByDefault
        self.customRelativePath = customRelativePath
        self.customIsFile = customIsFile
        self.customAutoSelect = customAutoSelect
        self.hardLinkDuplicatesSkipped = hardLinkDuplicatesSkipped
        self.identityVerified = identityVerified
    }

    // Stage 69: wrapping like every measure sum that feeds
    // these fields — sparse-file logical sizes can sum past
    // UInt64.max and the plain addition trapped.
    private enum CodingKeys: String, CodingKey {
        case id, kind, instanceID, bundleID, displayName
        case containerPath, containerIdentity, targetSnapshots
        case cacheLogicalBytes, cacheAllocatedBytes
        case tempLogicalBytes, tempAllocatedBytes
        case cacheKnown, tempKnown, limited, excluded
        case selectedByDefault, customRelativePath, customIsFile
        case customAutoSelect, hardLinkDuplicatesSkipped
        case identityVerified
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(CacheTargetKind.self, forKey: .kind)
        instanceID = try c.decodeIfPresent(String.self, forKey: .instanceID)
        bundleID = try c.decodeIfPresent(String.self, forKey: .bundleID)
        displayName = try c.decode(String.self, forKey: .displayName)
        containerPath = try c.decodeIfPresent(String.self, forKey: .containerPath)
        containerIdentity = try c.decodeIfPresent(
            ContainerFileIdentity.self, forKey: .containerIdentity)
        targetSnapshots = try c.decode(
            [CacheTargetSnapshot].self, forKey: .targetSnapshots)
        cacheLogicalBytes = try c.decode(UInt64.self, forKey: .cacheLogicalBytes)
        cacheAllocatedBytes = try c.decode(UInt64.self, forKey: .cacheAllocatedBytes)
        tempLogicalBytes = try c.decode(UInt64.self, forKey: .tempLogicalBytes)
        tempAllocatedBytes = try c.decode(UInt64.self, forKey: .tempAllocatedBytes)
        cacheKnown = try c.decode(Bool.self, forKey: .cacheKnown)
        tempKnown = try c.decode(Bool.self, forKey: .tempKnown)
        limited = try c.decode(Bool.self, forKey: .limited)
        excluded = try c.decode(Bool.self, forKey: .excluded)
        selectedByDefault = try c.decode(Bool.self, forKey: .selectedByDefault)
        customRelativePath = try c.decodeIfPresent(
            String.self, forKey: .customRelativePath)
        customIsFile = try c.decode(Bool.self, forKey: .customIsFile)
        customAutoSelect = try c.decode(Bool.self, forKey: .customAutoSelect)
        hardLinkDuplicatesSkipped = try c.decode(
            Int.self, forKey: .hardLinkDuplicatesSkipped)
        // Pre-0.3.7 persisted entries had no unknown-container
        // rows; absence means verified.
        identityVerified = try c.decodeIfPresent(
            Bool.self, forKey: .identityVerified) ?? true
    }

    public var totalLogicalBytes: UInt64 { cacheLogicalBytes &+ tempLogicalBytes }
    public var totalAllocatedBytes: UInt64 { cacheAllocatedBytes &+ tempAllocatedBytes }
}

public struct CacheScanReport: Codable, Sendable, Hashable {
    public let entries: [CacheScanEntry]
    public let checkedContainers: Int
    public let limitedContainers: Int
    public let excludedCount: Int
    public let totalReclaimableLogicalBytes: UInt64
    public let totalReclaimableAllocatedBytes: UInt64
    public let totalHardLinkDuplicatesSkipped: Int
    public let completed: Bool
    public let cancelled: Bool
    /// Some scope was never scanned at all (root refused,
    /// lease ended mid-walk, crash logs unscanned, guests
    /// unchecked, identity-unreadable containers with no
    /// row, invalid custom targets) as opposed to merely
    /// containing enumerated locked limited rows. The UI
    /// may only say "scan finished, N locked" when this is
    /// false; deriving that from note text misreported
    /// every unscanned scope that also had a limited row
    /// (agy 0.3.9 P1). Conservative default: a report whose
    /// producer did not say is treated as unscanned unless
    /// it completed.
    public let hasUnscannedScope: Bool
    public let notes: [String]
    /// When the scan started; cleaning skips items modified after this.
    public let scannedAt: Date?

    public init(
        entries: [CacheScanEntry],
        checkedContainers: Int,
        limitedContainers: Int,
        excludedCount: Int,
        totalReclaimableLogicalBytes: UInt64,
        totalReclaimableAllocatedBytes: UInt64,
        totalHardLinkDuplicatesSkipped: Int = 0,
        completed: Bool,
        cancelled: Bool,
        hasUnscannedScope: Bool? = nil,
        notes: [String] = [],
        scannedAt: Date? = nil
    ) {
        self.entries = entries
        self.checkedContainers = checkedContainers
        self.limitedContainers = limitedContainers
        self.excludedCount = excludedCount
        self.totalReclaimableLogicalBytes = totalReclaimableLogicalBytes
        self.totalReclaimableAllocatedBytes = totalReclaimableAllocatedBytes
        self.totalHardLinkDuplicatesSkipped = totalHardLinkDuplicatesSkipped
        self.completed = completed
        self.cancelled = cancelled
        self.hasUnscannedScope = hasUnscannedScope ?? !completed
        self.notes = notes
        self.scannedAt = scannedAt
    }

    private enum CodingKeys: String, CodingKey {
        case entries, checkedContainers, limitedContainers
        case excludedCount, totalReclaimableLogicalBytes
        case totalReclaimableAllocatedBytes
        case totalHardLinkDuplicatesSkipped, completed
        case cancelled, hasUnscannedScope, notes, scannedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entries = try c.decode([CacheScanEntry].self, forKey: .entries)
        checkedContainers = try c.decode(
            Int.self, forKey: .checkedContainers)
        limitedContainers = try c.decode(
            Int.self, forKey: .limitedContainers)
        excludedCount = try c.decode(Int.self, forKey: .excludedCount)
        totalReclaimableLogicalBytes = try c.decode(
            UInt64.self, forKey: .totalReclaimableLogicalBytes)
        totalReclaimableAllocatedBytes = try c.decode(
            UInt64.self, forKey: .totalReclaimableAllocatedBytes)
        totalHardLinkDuplicatesSkipped = try c.decodeIfPresent(
            Int.self, forKey: .totalHardLinkDuplicatesSkipped) ?? 0
        completed = try c.decode(Bool.self, forKey: .completed)
        cancelled = try c.decode(Bool.self, forKey: .cancelled)
        // Pre-0.3.9 reports carry no structured scope flag:
        // an incomplete one must not claim "finished with
        // locked rows" on no evidence.
        hasUnscannedScope = try c.decodeIfPresent(
            Bool.self, forKey: .hasUnscannedScope) ?? !completed
        notes = try c.decodeIfPresent(
            [String].self, forKey: .notes) ?? []
        scannedAt = try c.decodeIfPresent(
            Date.self, forKey: .scannedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(entries, forKey: .entries)
        try c.encode(checkedContainers, forKey: .checkedContainers)
        try c.encode(limitedContainers, forKey: .limitedContainers)
        try c.encode(excludedCount, forKey: .excludedCount)
        try c.encode(
            totalReclaimableLogicalBytes,
            forKey: .totalReclaimableLogicalBytes)
        try c.encode(
            totalReclaimableAllocatedBytes,
            forKey: .totalReclaimableAllocatedBytes)
        try c.encode(
            totalHardLinkDuplicatesSkipped,
            forKey: .totalHardLinkDuplicatesSkipped)
        try c.encode(completed, forKey: .completed)
        try c.encode(cancelled, forKey: .cancelled)
        try c.encode(hasUnscannedScope, forKey: .hasUnscannedScope)
        try c.encode(notes, forKey: .notes)
        try c.encodeIfPresent(scannedAt, forKey: .scannedAt)
    }

    /// Entries the user can actually clean right now: the
    /// honest "the other N" beside the locked limited rows.
    /// checkedContainers - limitedContainers mixed scopes
    /// (limited includes custom/crash/identity/guest counts
    /// outside checked; checked includes excluded rows).
    public var cleanableEntryCount: Int {
        entries.filter {
            !$0.limited && !$0.excluded && $0.identityVerified
        }.count
    }
}

public struct CacheCleanFailure: Codable, Sendable, Hashable {
    public let entryID: String
    public let path: String
    public let reason: String

    public init(entryID: String, path: String, reason: String) {
        self.entryID = entryID
        self.path = path
        self.reason = reason
    }
}

public struct CacheCleanResult: Codable, Sendable, Hashable {
    public let deletedLogicalBytes: UInt64
    public let deletedAllocatedBytes: UInt64
    public let deletedItemCount: Int
    public let cleanedEntryIDs: [String]
    public let skippedExcludedIDs: [String]
    public let skippedInvalidIDs: [String]
    public let failures: [CacheCleanFailure]
    public let remainingAllocatedBytesByEntry: [String: UInt64]
    public let cancelled: Bool

    public init(
        deletedLogicalBytes: UInt64,
        deletedAllocatedBytes: UInt64,
        deletedItemCount: Int,
        cleanedEntryIDs: [String],
        skippedExcludedIDs: [String],
        skippedInvalidIDs: [String],
        failures: [CacheCleanFailure],
        remainingAllocatedBytesByEntry: [String: UInt64] = [:],
        cancelled: Bool
    ) {
        self.deletedLogicalBytes = deletedLogicalBytes
        self.deletedAllocatedBytes = deletedAllocatedBytes
        self.deletedItemCount = deletedItemCount
        self.cleanedEntryIDs = cleanedEntryIDs
        self.skippedExcludedIDs = skippedExcludedIDs
        self.skippedInvalidIDs = skippedInvalidIDs
        self.failures = failures
        self.remainingAllocatedBytesByEntry = remainingAllocatedBytesByEntry
        self.cancelled = cancelled
    }
}

// MARK: - Usage Analyzer Models

public struct FileIdentityKey: Hashable, Sendable, Codable {
    public let device: UInt64
    public let inode: UInt64

    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }
}

public struct UsageItemEntry: Codable, Sendable, Hashable, Identifiable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let isDirectory: Bool
    public let logicalBytes: UInt64
    public let allocatedBytes: UInt64
    public let fileCount: Int
    public let directoryCount: Int
    public let symlinkCount: Int
    public let hardLinkDuplicatesSkipped: Int
    public let inaccessibleCount: Int
    public let isPartial: Bool

    public init(
        name: String,
        path: String,
        isDirectory: Bool,
        logicalBytes: UInt64,
        allocatedBytes: UInt64,
        fileCount: Int,
        directoryCount: Int,
        symlinkCount: Int,
        hardLinkDuplicatesSkipped: Int,
        inaccessibleCount: Int,
        isPartial: Bool
    ) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.logicalBytes = logicalBytes
        self.allocatedBytes = allocatedBytes
        self.fileCount = fileCount
        self.directoryCount = directoryCount
        self.symlinkCount = symlinkCount
        self.hardLinkDuplicatesSkipped = hardLinkDuplicatesSkipped
        self.inaccessibleCount = inaccessibleCount
        self.isPartial = isPartial
    }
}

public struct UsageSlice: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let label: String
    public let path: String?
    public let bytes: UInt64
    public let fraction: Double
    public let isOther: Bool
    public let itemIndices: [Int]

    public init(
        id: String,
        label: String,
        path: String?,
        bytes: UInt64,
        fraction: Double,
        isOther: Bool,
        itemIndices: [Int]
    ) {
        self.id = id
        self.label = label
        self.path = path
        self.bytes = bytes
        self.fraction = fraction
        self.isOther = isOther
        self.itemIndices = itemIndices
    }
}

public struct UsageAnalysisReport: Codable, Sendable, Hashable {
    public let rootPath: String
    public let totalLogicalBytes: UInt64
    public let totalAllocatedBytes: UInt64
    public let totalFiles: Int
    public let totalDirectories: Int
    public let totalSymlinks: Int
    public let hardLinkDuplicatesSkipped: Int
    public let inaccessibleCount: Int
    public let children: [UsageItemEntry]
    public let largestFiles: [UsageItemEntry]
    public let slices: [UsageSlice]
    public let completed: Bool
    public let cancelled: Bool

    public init(
        rootPath: String,
        totalLogicalBytes: UInt64,
        totalAllocatedBytes: UInt64,
        totalFiles: Int,
        totalDirectories: Int,
        totalSymlinks: Int,
        hardLinkDuplicatesSkipped: Int,
        inaccessibleCount: Int,
        children: [UsageItemEntry],
        largestFiles: [UsageItemEntry],
        slices: [UsageSlice],
        completed: Bool,
        cancelled: Bool
    ) {
        self.rootPath = rootPath
        self.totalLogicalBytes = totalLogicalBytes
        self.totalAllocatedBytes = totalAllocatedBytes
        self.totalFiles = totalFiles
        self.totalDirectories = totalDirectories
        self.totalSymlinks = totalSymlinks
        self.hardLinkDuplicatesSkipped = hardLinkDuplicatesSkipped
        self.inaccessibleCount = inaccessibleCount
        self.children = children
        self.largestFiles = largestFiles
        self.slices = slices
        self.completed = completed
        self.cancelled = cancelled
    }
}

// MARK: - Cooperative Cancellation

public final class AppCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public var isCancelled: Bool {
        if Task.isCancelled { return true }
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}
