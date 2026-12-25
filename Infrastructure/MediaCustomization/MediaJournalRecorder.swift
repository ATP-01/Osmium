// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation

public enum MediaDigest {
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }
}

public struct MediaJournalItemSpec: Sendable, Hashable {
    public let assetID: String
    public let relativePath: String
    public let beforeExisted: Bool
    public let beforeData: Data?
    public let afterExisted: Bool
    public let afterData: Data?

    public init(
        assetID: String,
        relativePath: String,
        beforeExisted: Bool,
        beforeData: Data?,
        afterExisted: Bool,
        afterData: Data?
    ) {
        self.assetID = assetID
        self.relativePath = relativePath
        self.beforeExisted = beforeExisted
        self.beforeData = beforeData
        self.afterExisted = afterExisted
        self.afterData = afterData
    }
}

public final class MediaJournalRecorder: Sendable {
    private let journalStore: any JournalStoreProtocol
    private let blobStore: (any BlobStoreProtocol)?

    public init(
        journalStore: any JournalStoreProtocol,
        blobStore: (any BlobStoreProtocol)? = nil
    ) {
        self.journalStore = journalStore
        self.blobStore = blobStore
    }

    public func ensureNotBlocked(assetIDs: [String]) async throws {
        for assetID in assetIDs {
            if let blocked = try await journalStore.blockedJournal(for: assetID) {
                throw MediaCustomizationError.assetBlockedForRecovery(
                    assetID: assetID,
                    transactionID: blocked.id
                )
            }
        }
    }

    public func prepareBatch(
        taskID: UUID = UUID(),
        items: [MediaJournalItemSpec]
    ) async throws -> [WriteTransactionJournal] {
        try await ensureNotBlocked(assetIDs: items.map(\.assetID))

        var journals: [WriteTransactionJournal] = []
        journals.reserveCapacity(items.count)

        for item in items {
            let beforeHash = item.beforeData.map { MediaDigest.sha256Hex($0) }
            let beforeBytes = Int64(item.beforeData?.count ?? 0)
            let afterHash = item.afterData.map { MediaDigest.sha256Hex($0) }
            let afterBytes = Int64(item.afterData?.count ?? 0)

            var backupDigest = beforeHash
            if let blobStore, item.beforeExisted, let beforeData = item.beforeData {
                let record = try await blobStore.store(data: beforeData)
                backupDigest = record.digest
            }

            var targetDigest = afterHash
            if let blobStore, item.afterExisted, let afterData = item.afterData {
                let record = try await blobStore.store(data: afterData)
                targetDigest = record.digest
            }

            let journal = WriteTransactionJournal(
                taskID: taskID,
                assetID: item.assetID,
                relativePath: item.relativePath,
                phase: .prepared,
                beforeExisted: item.beforeExisted,
                beforeHash: beforeHash,
                beforeBytes: beforeBytes,
                afterExisted: item.afterExisted,
                afterHash: afterHash,
                afterBytes: afterBytes,
                backupVersionID: UUID(),
                backupBlobDigest: backupDigest,
                targetBlobDigest: targetDigest
            )
            try await journalStore.save(journal)
            journals.append(journal)
        }

        return journals
    }

    public func transition(
        _ journal: inout WriteTransactionJournal,
        to phase: TransactionPhase,
        errorMessage: String? = nil,
        needsManualResolution: Bool? = nil
    ) async throws {
        journal.phase = phase
        if let errorMessage {
            journal.errorMessage = errorMessage
        }
        if let needsManualResolution {
            journal.needsManualResolution = needsManualResolution
        }
        journal.updatedAt = Date()
        try await journalStore.save(journal)
    }

    public func markFailedBestEffort(
        _ journals: inout [WriteTransactionJournal],
        indices: [Int],
        errorMessage: String,
        needsManualResolution: Bool = false
    ) async {
        for index in indices where journals.indices.contains(index) {
            journals[index].phase = .failed
            journals[index].errorMessage = errorMessage
            if needsManualResolution {
                journals[index].needsManualResolution = true
            }
            journals[index].updatedAt = Date()
            try? await journalStore.save(journals[index])
        }
    }

    public func markRollingBackBestEffort(
        _ journals: inout [WriteTransactionJournal],
        indices: [Int],
        errorMessage: String
    ) async {
        for index in indices where journals.indices.contains(index) {
            journals[index].phase = .rollingBack
            journals[index].errorMessage = errorMessage
            journals[index].updatedAt = Date()
            try? await journalStore.save(journals[index])
        }
    }
}
