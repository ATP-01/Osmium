//
//  OsmiumEditorJournalBridge.swift
//  Osmium
//
//  Composes editor writes (Plist, Text, Hex in-place patch, SQLite save/restore)
//  with Osmium's BlobStoreProtocol, VersionStoreProtocol, and JournalStoreProtocol.
//

import CryptoKit
import Darwin
import Foundation

public final class OsmiumEditorJournalBridge: EditorJournalBridge, EditorDocumentWriter, Sendable {
    private let blobStore: any BlobStoreProtocol
    private let versionStore: any VersionStoreProtocol
    private let journalStore: any JournalStoreProtocol
    private let ioHooks: POSIXIOHooks

    public init(
        blobStore: any BlobStoreProtocol,
        versionStore: any VersionStoreProtocol,
        journalStore: any JournalStoreProtocol,
        ioHooks: POSIXIOHooks = .system
    ) {
        self.blobStore = blobStore
        self.versionStore = versionStore
        self.journalStore = journalStore
        self.ioHooks = ioHooks
    }

    public func prepareBackupAndJournal(
        context: EditorWriteContext,
        primaryBeforeData: Data?,
        companionBeforeEntries: [EditorBackupEntry] = [],
        targetData: Data?,
        backupDirection: VersionDirection = .preWriteBackup
    ) async throws -> EditorPreparedTransaction {
        if let blocked = try await journalStore.blockedJournal(for: context.assetID) {
            throw OsmiumError.assetBlockedForRecovery(assetID: context.assetID, transactionID: blocked.id)
        }

        let existingVersions = try await versionStore.versions(for: context.assetID)
        let parentVersionID = existingVersions.first?.id
        let isFirstBaseline = existingVersions.isEmpty

        let beforeExisted = primaryBeforeData != nil
        var backupBlobDigest: String?
        let beforeBytes: Int64
        if let primaryBeforeData {
            let stored = try await blobStore.store(data: primaryBeforeData)
            backupBlobDigest = stored.digest
            beforeBytes = stored.bytes
        } else {
            beforeBytes = 0
        }

        var entries: [VersionEntry] = [
            VersionEntry(
                relativePath: context.relativePath,
                existed: beforeExisted,
                blobDigest: backupBlobDigest,
                bytes: beforeBytes
            )
        ]

        for companion in companionBeforeEntries {
            if companion.existed, let data = companion.data {
                let stored = try await blobStore.store(data: data)
                entries.append(
                    VersionEntry(
                        relativePath: companion.relativePath,
                        existed: true,
                        blobDigest: stored.digest,
                        bytes: stored.bytes
                    )
                )
            } else {
                entries.append(
                    VersionEntry(
                        relativePath: companion.relativePath,
                        existed: false,
                        blobDigest: nil,
                        bytes: 0
                    )
                )
            }
        }

        let targetBlobDigest: String?
        let targetBytes: Int64
        if let targetData {
            let stored = try await blobStore.store(data: targetData)
            targetBlobDigest = stored.digest
            targetBytes = stored.bytes
        } else {
            targetBlobDigest = nil
            targetBytes = 0
        }

        let backupManifest = VersionManifest(
            versionID: UUID(),
            assetID: context.assetID,
            parentVersionID: parentVersionID,
            direction: backupDirection,
            taskID: context.taskID,
            note: context.note,
            entries: entries
        )
        let backupRecord = try await versionStore.save(
            manifest: backupManifest,
            relativePath: context.relativePath,
            pinned: isFirstBaseline
        )

        let journal = WriteTransactionJournal(
            taskID: context.taskID,
            assetID: context.assetID,
            relativePath: context.relativePath,
            phase: .prepared,
            beforeExisted: beforeExisted,
            beforeHash: backupBlobDigest,
            beforeBytes: beforeBytes,
            afterExisted: targetData != nil,
            afterHash: targetBlobDigest,
            afterBytes: targetBytes,
            backupVersionID: backupRecord.id,
            backupBlobDigest: backupBlobDigest,
            targetBlobDigest: targetBlobDigest
        )
        try await journalStore.save(journal)

        return EditorPreparedTransaction(
            transactionID: journal.id,
            taskID: context.taskID,
            assetID: context.assetID,
            backupVersionID: backupRecord.id,
            backupBlobDigest: backupBlobDigest,
            beforeExisted: beforeExisted,
            beforeHash: backupBlobDigest,
            beforeBytes: beforeBytes,
            expectedAfterDigest: targetBlobDigest,
            expectedAfterBytes: targetBytes
        )
    }

    public func markWriting(transactionID: UUID) async throws {
        guard var journal = try await journalStore.journal(id: transactionID) else {
            throw OsmiumError.transactionNotFound(transactionID)
        }
        journal.phase = .writing
        journal.updatedAt = Date()
        try await journalStore.save(journal)
    }

    public func markVerifying(transactionID: UUID) async throws {
        guard var journal = try await journalStore.journal(id: transactionID) else {
            throw OsmiumError.transactionNotFound(transactionID)
        }
        journal.phase = .verifying
        journal.updatedAt = Date()
        try await journalStore.save(journal)
    }

    public func completeTransaction(
        _ prepared: EditorPreparedTransaction,
        context: EditorWriteContext,
        committedData: Data?,
        companionAfterEntries: [EditorBackupEntry] = [],
        commitDirection: VersionDirection = .postWriteCommit
    ) async throws -> EditorCommitReceipt {
        let verifiedDigest: String?
        let verifiedBytes: Int64
        if let committedData {
            let stored = try await blobStore.store(data: committedData)
            verifiedDigest = stored.digest
            verifiedBytes = stored.bytes
        } else {
            verifiedDigest = nil
            verifiedBytes = 0
        }

        var entries: [VersionEntry] = [
            VersionEntry(
                relativePath: context.relativePath,
                existed: committedData != nil,
                blobDigest: verifiedDigest,
                bytes: verifiedBytes
            )
        ]

        for companion in companionAfterEntries {
            if companion.existed, let data = companion.data {
                let stored = try await blobStore.store(data: data)
                entries.append(
                    VersionEntry(
                        relativePath: companion.relativePath,
                        existed: true,
                        blobDigest: stored.digest,
                        bytes: stored.bytes
                    )
                )
            } else {
                entries.append(
                    VersionEntry(
                        relativePath: companion.relativePath,
                        existed: false,
                        blobDigest: nil,
                        bytes: 0
                    )
                )
            }
        }

        let commitManifest = VersionManifest(
            versionID: UUID(),
            assetID: context.assetID,
            parentVersionID: prepared.backupVersionID,
            direction: commitDirection,
            taskID: prepared.taskID,
            note: context.note,
            entries: entries
        )
        let committedVersion = try await versionStore.save(
            manifest: commitManifest,
            relativePath: context.relativePath,
            pinned: false
        )

        if var journal = try await journalStore.journal(id: prepared.transactionID) {
            journal.stagedRelativePath = nil
            journal.phase = .completed
            journal.updatedAt = Date()
            try await journalStore.save(journal)
        }

        return EditorCommitReceipt(
            transactionID: prepared.transactionID,
            taskID: prepared.taskID,
            backupVersionID: prepared.backupVersionID,
            committedVersionID: committedVersion.id,
            verifiedHash: verifiedDigest,
            verifiedBytes: verifiedBytes
        )
    }

    public func failTransaction(
        _ prepared: EditorPreparedTransaction,
        errorMessage: String,
        needsManualResolution: Bool
    ) async {
        guard var journal = try? await journalStore.journal(id: prepared.transactionID) else {
            return
        }
        journal.phase = .failed
        journal.errorMessage = errorMessage
        journal.needsManualResolution = needsManualResolution
        journal.updatedAt = Date()
        try? await journalStore.save(journal)
    }

    /// Whole-document transactional save (for Plist / Text):
    /// checks generation, backs up original into Osmium blob/version/journal stores,
    /// writes, rereads & verifies SHA-256, and rolls back automatically on
    /// verification failure.
    ///
    /// Inside Osmium's own sandbox the write is staged + atomically renamed.
    /// Outside it (privileged locations) an existing target is written in
    /// place — truncate/write/fsync on the same inode — so mode, owner and
    /// inode survive and no staging file is created in a system directory.
    /// A missing privileged parent is an error, never silently created.
    public func saveDocumentData(
        _ data: Data,
        to targetURL: URL,
        expectedGeneration: FileGenerationStamp?,
        context: EditorWriteContext
    ) async throws -> (generation: FileGenerationStamp, receipt: EditorCommitReceipt) {
        let canonical = POSIXFileIO.canonicalVarURL(targetURL)
        let fm = FileManager()
        let parentDir = canonical.deletingLastPathComponent()
        let ownSandbox = Self.isInsideOwnSandbox(canonical)

        let existingData: Data?
        let existingGeneration: FileGenerationStamp?
        if fm.fileExists(atPath: canonical.path) {
            let loaded = try POSIXFileIO.readRegularFileWithGeneration(at: canonical, hooks: ioHooks)
            if let expectedGeneration, loaded.generation != expectedGeneration {
                throw EditorError.generationChanged(
                    "The file changed on disk since it was opened. Your edits were not written."
                )
            }
            existingData = loaded.data
            existingGeneration = loaded.generation
        } else {
            if expectedGeneration != nil {
                throw EditorError.generationChanged("The file no longer exists at \(canonical.lastPathComponent).")
            }
            existingData = nil
            existingGeneration = nil
        }

        if !fm.fileExists(atPath: parentDir.path) {
            guard ownSandbox else {
                throw EditorError.fileNotFound(parentDir.path)
            }
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }

        let prepared = try await prepareBackupAndJournal(
            context: context,
            primaryBeforeData: existingData,
            companionBeforeEntries: [],
            targetData: data,
            backupDirection: .preWriteBackup
        )

        let stagedURL = parentDir.appendingPathComponent(".osmium-stage-\(prepared.transactionID.uuidString).tmp")
        // Only a write that actually changed the target may roll back. A
        // failed staging write or rename never mutated anything, and
        // "rolling back" then would replace a good file for no reason.
        var mutated = false

        do {
            let expectedDigest = sha256Hex(data)
            try await markWriting(transactionID: prepared.transactionID)

            if ownSandbox {
                try writeAndSyncFile(data, to: stagedURL)
                let stagedRead = try Data(contentsOf: stagedURL, options: .uncached)
                guard sha256Hex(stagedRead) == expectedDigest, stagedRead.count == data.count else {
                    throw EditorError.verificationFailed("Staged file failed SHA-256 verification.")
                }
                if let expectedGeneration {
                    let currentGen = try POSIXFileIO.captureGeneration(at: canonical)
                    guard currentGen == expectedGeneration else {
                        throw EditorError.generationChanged(
                            "The file changed before atomic replacement. Your edits were not written."
                        )
                    }
                }
                try atomicRename(from: stagedURL, to: canonical)
                mutated = true
                POSIXFileIO.syncDirectory(at: parentDir)
            } else if existingData != nil {
                try writeInPlace(
                    data,
                    to: canonical,
                    expectedGeneration: existingGeneration,
                    mutated: &mutated
                )
            } else {
                try createExclusively(data, at: canonical, mutated: &mutated)
                POSIXFileIO.syncDirectory(at: parentDir)
            }

            try await markVerifying(transactionID: prepared.transactionID)
            let verified = try POSIXFileIO.readRegularFileWithGeneration(at: canonical, hooks: ioHooks)
            guard sha256Hex(verified.data) == expectedDigest, verified.data.count == data.count else {
                throw EditorError.verificationFailed("Post-write reread SHA-256 mismatch.")
            }

            let receipt = try await completeTransaction(
                prepared,
                context: context,
                committedData: verified.data,
                companionAfterEntries: [],
                commitDirection: .postWriteCommit
            )
            return (verified.generation, receipt)
        } catch {
            try? fm.removeItem(at: stagedURL)
            if !mutated {
                await failTransaction(prepared, errorMessage: error.localizedDescription, needsManualResolution: false)
                throw error
            }

            do {
                try rollbackDocument(targetURL: canonical, originalData: existingData, ownSandbox: ownSandbox)
                await failTransaction(
                    prepared,
                    errorMessage: "Rolled back after write error: \(error.localizedDescription)",
                    needsManualResolution: false
                )
            } catch let rollbackError {
                await failTransaction(
                    prepared,
                    errorMessage: "Rollback failed: \(rollbackError.localizedDescription)",
                    needsManualResolution: true
                )
                throw EditorError.rollbackFailed(
                    original: error.localizedDescription,
                    rollback: rollbackError.localizedDescription
                )
            }
            throw error
        }
    }

    /// True when the target lives in Osmium's own container, where staged
    /// rename is safe. Everything else is treated as privileged.
    static func isInsideOwnSandbox(_ url: URL) -> Bool {
        let home = POSIXFileIO.canonicalVarPath(
            URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        )
        let path = POSIXFileIO.canonicalVarPath(url.standardizedFileURL.path)
        return path == home || path.hasPrefix(home + "/")
    }

    /// Truncate/write/fsync on the existing inode. `mutated` flips only
    /// once truncation is about to happen, after the generation recheck.
    func writeInPlace(
        _ data: Data,
        to targetURL: URL,
        expectedGeneration: FileGenerationStamp?,
        mutated: inout Bool
    ) throws {
        let fd: Int32 = targetURL.withUnsafeFileSystemRepresentation { ptr in
            guard let ptr else {
                errno = EINVAL
                return -1
            }
            return Darwin.open(ptr, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            let err = errno
            throw EditorError.posixFailure(
                operation: "open(O_WRONLY)",
                code: err,
                message: POSIXFileIO.errnoMessage(err)
            )
        }
        defer { Darwin.close(fd) }
        let current = try POSIXFileIO.captureGeneration(fd: fd, pathForError: targetURL.path)
        if let expectedGeneration, current != expectedGeneration {
            throw EditorError.generationChanged(
                "The file changed before it could be written. Your edits were not written."
            )
        }
        mutated = true
        guard Darwin.ftruncate(fd, 0) == 0 else {
            let err = errno
            throw EditorError.posixFailure(
                operation: "ftruncate",
                code: err,
                message: POSIXFileIO.errnoMessage(err)
            )
        }
        try POSIXFileIO.pwriteAll(fd: fd, offset: 0, data: data, hooks: ioHooks)
        try POSIXFileIO.syncDescriptor(fd)
    }

    /// Creates a new privileged file without following a symlink and
    /// without clobbering one that appeared meanwhile.
    private func createExclusively(
        _ data: Data,
        at targetURL: URL,
        mutated: inout Bool
    ) throws {
        let fd: Int32 = targetURL.withUnsafeFileSystemRepresentation { ptr in
            guard let ptr else {
                errno = EINVAL
                return -1
            }
            return Darwin.open(
                ptr,
                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                0o644
            )
        }
        guard fd >= 0 else {
            let err = errno
            if err == EEXIST {
                throw EditorError.generationChanged(
                    "A file appeared at \(targetURL.lastPathComponent) before it could be created. Your edits were not written."
                )
            }
            throw EditorError.posixFailure(
                operation: "open(O_CREAT|O_EXCL)",
                code: err,
                message: POSIXFileIO.errnoMessage(err)
            )
        }
        defer { Darwin.close(fd) }
        mutated = true
        try POSIXFileIO.pwriteAll(fd: fd, offset: 0, data: data, hooks: ioHooks)
        try POSIXFileIO.syncDescriptor(fd)
    }

    private func rollbackDocument(
        targetURL: URL,
        originalData: Data?,
        ownSandbox: Bool
    ) throws {
        let fm = FileManager()
        if let originalData {
            if ownSandbox {
                let parent = targetURL.deletingLastPathComponent()
                let rollbackStage = parent.appendingPathComponent(".osmium-rollback-\(UUID().uuidString).tmp")
                defer { try? fm.removeItem(at: rollbackStage) }
                try writeAndSyncFile(originalData, to: rollbackStage)
                try atomicRename(from: rollbackStage, to: targetURL)
                POSIXFileIO.syncDirectory(at: parent)
            } else {
                var rollbackMutated = false
                try writeInPlace(
                    originalData,
                    to: targetURL,
                    expectedGeneration: nil,
                    mutated: &rollbackMutated
                )
            }
            let reread = try Data(contentsOf: targetURL, options: .uncached)
            guard sha256Hex(reread) == sha256Hex(originalData) else {
                throw EditorError.verificationFailed("Rollback verification hash mismatch.")
            }
        } else if fm.fileExists(atPath: targetURL.path) {
            try fm.removeItem(at: targetURL)
        }
    }

    private func writeAndSyncFile(_ data: Data, to fileURL: URL) throws {
        let fm = FileManager()
        guard fm.createFile(atPath: fileURL.path, contents: nil) else {
            throw EditorError.posixFailure(operation: "createFile", code: errno, message: POSIXFileIO.errnoMessage(errno))
        }
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try POSIXFileIO.syncDescriptor(handle.fileDescriptor)
    }

    private func atomicRename(from sourceURL: URL, to destinationURL: URL) throws {
        let rc: Int32 = sourceURL.withUnsafeFileSystemRepresentation { src in
            destinationURL.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else {
                    errno = EINVAL
                    return -1
                }
                return Darwin.rename(src, dst)
            }
        }
        if rc != 0 {
            let err = errno
            throw EditorError.posixFailure(operation: "rename", code: err, message: POSIXFileIO.errnoMessage(err))
        }
    }

    private func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
