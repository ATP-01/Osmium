import Foundation

public protocol BlobStoreProtocol: Sendable {
    func store(data: Data) async throws -> BlobRecord
    func read(digest: String) async throws -> Data
    func verify(digest: String) async throws -> Bool
    func record(for digest: String) async throws -> BlobRecord?
    func decrementRef(digest: String) async throws
}

public protocol VersionStoreProtocol: Sendable {
    func save(manifest: VersionManifest, relativePath: String, pinned: Bool) async throws -> VersionRecord
    func version(id: UUID) async throws -> VersionRecord?
    func manifest(for versionID: UUID, assetID: String) async throws -> VersionManifest?
    func versions(for assetID: String) async throws -> [VersionRecord]
    func allVersions() async throws -> [VersionRecord]
    func latestVersion(for assetID: String) async throws -> VersionRecord?
}

public protocol TaskStoreProtocol: Sendable {
    func save(_ task: TaskRecord) async throws
    func task(id: UUID) async throws -> TaskRecord?
    func task(idempotencyKey: String) async throws -> TaskRecord?
    func allTasks() async throws -> [TaskRecord]
}

public protocol JournalStoreProtocol: Sendable {
    func save(_ journal: WriteTransactionJournal) async throws
    func journal(id: UUID) async throws -> WriteTransactionJournal?
    func allJournals() async throws -> [WriteTransactionJournal]
    func incompleteJournals() async throws -> [WriteTransactionJournal]
    func blockedJournals() async throws -> [WriteTransactionJournal]
    func blockedJournal(for assetID: String) async throws -> WriteTransactionJournal?
}
