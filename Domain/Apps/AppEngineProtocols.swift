import Foundation

// MARK: - Narrow Protocols Composing with Existing Versioning & Transactions

/// Narrow bridge to Osmium's version & blob persistence (`VersionStoreProtocol` / `BlobStoreProtocol`).
public protocol AppVersionLedgerProtocol: Sendable {
    func storeBlob(_ data: Data) async throws -> BlobRecord
    func readBlob(digest: String) async throws -> Data
    func recordVersion(
        asset: Asset,
        relativePath: String,
        direction: VersionDirection,
        taskID: UUID,
        note: String?,
        entries: [VersionEntry],
        pinned: Bool
    ) async throws -> VersionRecord
    func latestVersion(for assetID: String) async throws -> VersionRecord?
    func versions(for assetID: String) async throws -> [VersionRecord]
}

/// Durable journal port for app restore crash-recovery and optional write-transaction synchronization.
public protocol AppTransactionJournalProtocol: Sendable {
    func saveRestoreJournal(_ journal: AppRestoreJournal) async throws -> Bool
    func loadActiveRestoreJournal() async throws -> AppRestoreJournal?
    func removeActiveRestoreJournal() async throws
    func setAsideUnreadableJournal(reason: String) async throws -> URL?
    func syncWriteTransaction(_ journal: WriteTransactionJournal) async throws
}

/// Narrow asset-level mutex port (`TaskCoordinator.withAssetLock`).
public protocol AppAssetLockProtocol: Sendable {
    func withAssetLock<R: Sendable>(
        for assetID: String,
        operation: @Sendable () async throws -> R
    ) async throws -> R
}

/// Narrow access & discovery hook for container roots and sandbox grants.
public protocol AppContainerAccessProtocol: Sendable {
    func ensureAccess(to path: String) -> Bool
    func listContainerPaths(in rootPath: String) -> [String]
}

/// Optional deterministic fault-injection hook used in restore recovery testing.
public enum AppRestoreFaultStage: String, Sendable {
    case afterActiveJournalBeforeMutation
    case afterFirstPartRestoredBeforeCommit
    case onCommitJournal
}

public protocol AppRestoreFaultHook: Sendable {
    func shouldInterrupt(at stage: AppRestoreFaultStage) async throws
}
