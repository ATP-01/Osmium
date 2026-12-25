import Foundation

// MARK: - Narrow Adapters Composing with Osmium's Existing Storage & Coordinator

public struct VersionStoreAppLedgerAdapter: AppVersionLedgerProtocol {
    private let versionStore: any VersionStoreProtocol
    private let blobStore: any BlobStoreProtocol

    public init(
        versionStore: any VersionStoreProtocol,
        blobStore: any BlobStoreProtocol
    ) {
        self.versionStore = versionStore
        self.blobStore = blobStore
    }

    public func storeBlob(_ data: Data) async throws -> BlobRecord {
        try await blobStore.store(data: data)
    }

    public func readBlob(digest: String) async throws -> Data {
        try await blobStore.read(digest: digest)
    }

    public func recordVersion(
        asset: Asset,
        relativePath: String,
        direction: VersionDirection,
        taskID: UUID,
        note: String?,
        entries: [VersionEntry],
        pinned: Bool
    ) async throws -> VersionRecord {
        let parentID = try await versionStore.latestVersion(for: asset.id)?.id
        let manifest = VersionManifest(
            versionID: UUID(),
            assetID: asset.id,
            parentVersionID: parentID,
            direction: direction,
            taskID: taskID,
            note: note,
            entries: entries
        )
        return try await versionStore.save(
            manifest: manifest,
            relativePath: relativePath,
            pinned: pinned
        )
    }

    public func latestVersion(for assetID: String) async throws -> VersionRecord? {
        try await versionStore.latestVersion(for: assetID)
    }

    public func versions(for assetID: String) async throws -> [VersionRecord] {
        try await versionStore.versions(for: assetID)
    }
}

public actor FileAppRestoreJournalStore: AppTransactionJournalProtocol {
    public let journalURL: URL
    private let writeJournalStore: (any JournalStoreProtocol)?

    public init(
        directoryURL: URL,
        fileName: String = "active-restore.json",
        writeJournalStore: (any JournalStoreProtocol)? = nil
    ) {
        self.journalURL = directoryURL.appendingPathComponent(fileName)
        self.writeJournalStore = writeJournalStore
    }

    public init(
        storagePaths: StoragePaths,
        writeJournalStore: (any JournalStoreProtocol)? = nil
    ) {
        self.journalURL = storagePaths.journalDirectory.appendingPathComponent("active-app-restore.json")
        self.writeJournalStore = writeJournalStore
    }

    public func saveRestoreJournal(_ journal: AppRestoreJournal) async throws -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(journal)
        return try DurableFileWriter.writeAtomically(data, to: journalURL)
    }

    public func loadActiveRestoreJournal() async throws -> AppRestoreJournal? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: journalURL.path) else { return nil }
        let data = try Data(contentsOf: journalURL, options: .uncached)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(AppRestoreJournal.self, from: data)
    }

    public func removeActiveRestoreJournal() async throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: journalURL.path) else { return }
        try fm.removeItem(at: journalURL)
    }

    public func setAsideUnreadableJournal(reason: String) async throws -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: journalURL.path) else { return nil }
        let asideURL = journalURL
            .deletingLastPathComponent()
            .appendingPathComponent("restore-journal-set-aside-\(UUID().uuidString).json")
        try fm.moveItem(at: journalURL, to: asideURL)
        return asideURL
    }

    public func syncWriteTransaction(_ journal: WriteTransactionJournal) async throws {
        try await writeJournalStore?.save(journal)
    }
}

public struct TaskCoordinatorAssetLockAdapter: AppAssetLockProtocol {
    private let coordinator: TaskCoordinator

    public init(coordinator: TaskCoordinator) {
        self.coordinator = coordinator
    }

    public func withAssetLock<R: Sendable>(
        for assetID: String,
        operation: @Sendable () async throws -> R
    ) async throws -> R {
        try await coordinator.withAssetLock(for: assetID, operation: operation)
    }
}

public struct DirectPosixContainerAccess: AppContainerAccessProtocol {
    public init() {}

    public func ensureAccess(to path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    public func listContainerPaths(in rootPath: String) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: rootPath) else {
            return []
        }
        return names
            .filter { !$0.hasPrefix(".") }
            .sorted()
            .map { (rootPath as NSString).appendingPathComponent($0) }
    }
}
