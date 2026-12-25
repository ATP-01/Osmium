// SPDX-License-Identifier: GPL-3.0-only
import Darwin
import Foundation

public enum AuthorizedWriteStrategy: Sendable, Hashable {
    /// Stage a sibling temporary file in the target's parent directory and atomically rename.
    case atomicReplace
    /// Overwrite the target file in place, preserving its inode when directory-create access is unavailable.
    case inPlace
}

/// Caller-supplied access scope (sandbox extension / security-scoped URL / hotd0g lease)
/// for authorized system file URLs.
public struct AuthorizedAccessLease: Sendable {
    private let acquire: @Sendable (URL) throws -> Int64
    private let release: @Sendable (Int64) -> Void
    private let invalidate: @Sendable (Int64) -> Void

    public init(
        acquire: @escaping @Sendable (URL) throws -> Int64,
        release: @escaping @Sendable (Int64) -> Void,
        invalidate: @escaping @Sendable (Int64) -> Void = { _ in }
    ) {
        self.acquire = acquire
        self.release = release
        self.invalidate = invalidate
    }

    /// Passthrough lease for caller-authorized local/temporary URLs that do not require an OS sandbox token.
    public static let direct = AuthorizedAccessLease(
        acquire: { _ in 0 },
        release: { _ in }
    )

    public func withAccess<T>(to url: URL, _ body: () throws -> T) throws -> T {
        let handle = try acquireHandle(to: url)
        defer { releaseHandle(handle) }
        do {
            return try body()
        } catch {
            // Only an access-denied failure suggests the extension
            // is dead; evict then so the next checkout re-acquires.
            // Deterministic body errors (baseline conflict,
            // validation, ENOENT-class I/O) must keep the cached
            // handle, or every retry re-runs the daemon acquisition.
            // No retry either way: body may have partially written
            // before failing.
            if Self.isAccessDenied(error) {
                invalidate(handle)
            }
            throw error
        }
    }

    /// Access-denied class across the error types a tweak body can
    /// throw: the typed tweak error, Cocoa file-permission errors
    /// from FileManager/FileHandle, raw POSIX errors, and the
    /// executor's ioFailed wrapper (which embeds strerror text).
    private static func isAccessDenied(_ error: any Error) -> Bool {
        switch error {
        case SystemTweaksError.accessDenied:
            return true
        case SystemTweaksError.ioFailed(let message):
            return message.contains("Permission denied")
                || message.contains("Operation not permitted")
        default:
            break
        }
        let nsError = error as NSError
        switch (nsError.domain, nsError.code) {
        case (NSCocoaErrorDomain, CocoaError.Code.fileReadNoPermission.rawValue),
             (NSCocoaErrorDomain, CocoaError.Code.fileWriteNoPermission.rawValue),
             (NSPOSIXErrorDomain, Int(EACCES)),
             (NSPOSIXErrorDomain, Int(EPERM)):
            return true
        default:
            return false
        }
    }

    /// Acquires one handle the caller holds across a whole transaction
    /// (upstream GestaltX: one MobileGestalt race wraps read, backup,
    /// write and readback instead of re-racing per step). Pair with
    /// exactly one `releaseHandle`.
    public func acquireHandle(to url: URL) throws -> Int64 {
        let handle = try acquire(url)
        guard handle >= 0 else {
            throw SystemTweaksError.accessDenied("Authorization handle denied for \(url.path).")
        }
        return handle
    }

    public func releaseHandle(_ handle: Int64) {
        release(handle)
    }

    /// Held-handle counterpart of withAccess's eviction: a caller
    /// holding a handle across a whole transaction (MobileGestalt
    /// commit) reports failures here so an access-denied result
    /// evicts the dead extension instead of every retry checking
    /// out the same dead handle until TTL expiry.
    public func invalidateIfAccessDenied(_ error: any Error, handle: Int64) {
        if Self.isAccessDenied(error) {
            invalidate(handle)
        }
    }

}

public struct SystemTweaksTransactionContext: Sendable {
    public let paths: StoragePaths
    public let blobStore: any BlobStoreProtocol
    public let versionStore: any VersionStoreProtocol
    public let taskStore: any TaskStoreProtocol
    public let journalStore: any JournalStoreProtocol
    public let coordinator: TaskCoordinator

    public init(
        paths: StoragePaths,
        blobStore: any BlobStoreProtocol,
        versionStore: any VersionStoreProtocol,
        taskStore: any TaskStoreProtocol,
        journalStore: any JournalStoreProtocol,
        coordinator: TaskCoordinator
    ) {
        self.paths = paths
        self.blobStore = blobStore
        self.versionStore = versionStore
        self.taskStore = taskStore
        self.journalStore = journalStore
        self.coordinator = coordinator
    }

    public static func makeDefault(rootDirectory: URL) throws -> SystemTweaksTransactionContext {
        let paths = StoragePaths(rootDirectory: rootDirectory)
        try paths.ensureDirectoriesExist()
        let blobs = JSONBlobStore(paths: paths)
        let versions = JSONVersionStore(paths: paths)
        let tasks = JSONTaskStore(paths: paths)
        let journals = JSONJournalStore(paths: paths)
        let coordinator = TaskCoordinator(taskStore: tasks)
        return SystemTweaksTransactionContext(
            paths: paths,
            blobStore: blobs,
            versionStore: versions,
            taskStore: tasks,
            journalStore: journals,
            coordinator: coordinator
        )
    }
}

public struct AuthorizedWriteRequest: Sendable {
    public let idempotencyKey: String
    public let asset: Asset
    public let targetURL: URL
    public let targetData: Data?
    public let expectedBaseSnapshot: FileSnapshot?
    public let strategy: AuthorizedWriteStrategy
    public let preservePermissions: Bool
    public let defaultPermissions: Int
    public let note: String?
    public let postWriteValidator: (@Sendable (Data?) throws -> Void)?

    public init(
        idempotencyKey: String = UUID().uuidString,
        asset: Asset,
        targetURL: URL,
        targetData: Data?,
        expectedBaseSnapshot: FileSnapshot? = nil,
        strategy: AuthorizedWriteStrategy = .atomicReplace,
        preservePermissions: Bool = true,
        defaultPermissions: Int = 0o600,
        note: String? = nil,
        postWriteValidator: (@Sendable (Data?) throws -> Void)? = nil
    ) {
        self.idempotencyKey = idempotencyKey
        self.asset = asset
        self.targetURL = targetURL.standardizedFileURL
        self.targetData = targetData
        self.expectedBaseSnapshot = expectedBaseSnapshot
        self.strategy = strategy
        self.preservePermissions = preservePermissions
        self.defaultPermissions = defaultPermissions
        self.note = note
        self.postWriteValidator = postWriteValidator
    }
}

/// Executes verified, journaled Osmium transactions against caller-authorized file URLs.
public final class AuthorizedFileTransactionExecutor: Sendable {
    public let context: SystemTweaksTransactionContext
    public let lease: AuthorizedAccessLease
    private let writeOverride: (@Sendable (URL, Data?) throws -> Void)?

    public init(
        context: SystemTweaksTransactionContext,
        lease: AuthorizedAccessLease = .direct,
        writeOverride: (@Sendable (URL, Data?) throws -> Void)? = nil
    ) {
        self.context = context
        self.lease = lease
        self.writeOverride = writeOverride
    }

    /// Same context/journal, passthrough lease: caller already holds
    /// the authorization handle for the whole transaction.
    public func withDirectLease() -> AuthorizedFileTransactionExecutor {
        AuthorizedFileTransactionExecutor(
            context: context, lease: .direct, writeOverride: writeOverride)
    }

    public func readSnapshot(at url: URL) throws -> (snapshot: FileSnapshot, data: Data?, permissions: Int?) {
        let standardized = url.standardizedFileURL
        return try lease.withAccess(to: standardized) {
            try readRegularFile(at: standardized)
        }
    }

    public func commit(_ request: AuthorizedWriteRequest) async throws -> WriteReceipt {
        let targetExisted = request.targetData != nil
        let targetHash = request.targetData.map { TextDiffEngine.sha256Hex($0) }
        let planHash = TextDiffEngine.sha256Hex(
            "\(request.asset.id)|\(request.targetURL.path)|\(targetExisted)|\(targetHash ?? "absent")"
        )
        let stepNames = [
            "Precheck baseline",
            "Backup original",
            "Prepare journal",
            "Apply write",
            "Reread and verify SHA-256",
            "Commit version"
        ]

        return try await context.coordinator.runTask(
            idempotencyKey: request.idempotencyKey,
            kind: .safeWrite,
            assetID: request.asset.id,
            title: request.targetURL.lastPathComponent,
            planHash: planHash,
            stepNames: stepNames,
            existingResultResolver: { [self] completedTask in
                try await self.reconstructReceipt(from: completedTask)
            },
            operation: { [self] taskID, reportStep, bindTransaction in
                let receipt = try await self.execute(
                    taskID: taskID,
                    request: request,
                    backupDirection: .preWriteBackup,
                    commitDirection: .postWriteCommit,
                    reportStep: reportStep,
                    bindTransaction: bindTransaction
                )
                return (receipt, receipt.committedVersionID)
            }
        )
    }

    public func restoreVersion(
        versionID: UUID,
        asset: Asset,
        targetURL: URL,
        strategy: AuthorizedWriteStrategy = .atomicReplace,
        expectedBaseSnapshot: FileSnapshot? = nil,
        note: String? = nil,
        postWriteValidator: (@Sendable (Data?) throws -> Void)? = nil
    ) async throws -> WriteReceipt {
        guard let record = try await context.versionStore.version(id: versionID) else {
            throw OsmiumError.versionNotFound(versionID)
        }
        let targetData: Data?
        if record.existed {
            guard let digest = record.contentDigest else {
                throw OsmiumError.blobMissing(versionID.uuidString)
            }
            targetData = try await context.blobStore.read(digest: digest)
        } else {
            targetData = nil
        }

        let request = AuthorizedWriteRequest(
            asset: asset,
            targetURL: targetURL,
            targetData: targetData,
            expectedBaseSnapshot: expectedBaseSnapshot,
            strategy: strategy,
            note: note ?? "Restore \(versionID.uuidString.prefix(8))",
            postWriteValidator: postWriteValidator
        )

        let planHash = TextDiffEngine.sha256Hex(
            "restore|\(asset.id)|\(targetURL.path)|\(versionID.uuidString)|\(record.contentDigest ?? "absent")"
        )
        let stepNames = [
            "Precheck baseline",
            "Backup current state",
            "Prepare journal",
            "Apply restore",
            "Reread and verify SHA-256",
            "Commit restored version"
        ]

        return try await context.coordinator.runTask(
            idempotencyKey: request.idempotencyKey,
            kind: .restoreVersion,
            assetID: asset.id,
            title: targetURL.lastPathComponent,
            planHash: planHash,
            stepNames: stepNames,
            existingResultResolver: { [self] completedTask in
                try await self.reconstructReceipt(from: completedTask)
            },
            operation: { [self] taskID, reportStep, bindTransaction in
                let receipt = try await self.execute(
                    taskID: taskID,
                    request: request,
                    backupDirection: .preRestoreBackup,
                    commitDirection: .restoreCommit,
                    reportStep: reportStep,
                    bindTransaction: bindTransaction
                )
                return (receipt, receipt.committedVersionID)
            }
        )
    }

    private func reconstructReceipt(from completedTask: TaskRecord) async throws -> WriteReceipt? {
        guard let transactionID = completedTask.transactionID,
              let journal = try await context.journalStore.journal(id: transactionID),
              let committedVersionID = completedTask.resultVersionID else {
            return nil
        }
        return WriteReceipt(
            taskID: completedTask.id,
            transactionID: journal.id,
            backupVersionID: journal.backupVersionID,
            committedVersionID: committedVersionID,
            verifiedExisted: journal.afterExisted,
            verifiedHash: journal.afterHash,
            verifiedBytes: journal.afterBytes
        )
    }

    private func execute(
        taskID: UUID,
        request: AuthorizedWriteRequest,
        backupDirection: VersionDirection,
        commitDirection: VersionDirection,
        reportStep: @escaping @Sendable (TaskStepUpdate) async -> Void,
        bindTransaction: @escaping @Sendable (UUID) async -> Void
    ) async throws -> WriteReceipt {
        let targetURL = request.targetURL
        let relativePath = targetURL.path

        // Step 0: Precheck & baseline verification
        await reportStep(TaskStepUpdate(sequence: 0, status: .running))
        try Task.checkCancellation()

        if let blocked = try await context.journalStore.blockedJournal(for: request.asset.id) {
            await reportStep(TaskStepUpdate(sequence: 0, status: .failed, detail: "Blocked by unresolved transaction"))
            throw OsmiumError.assetBlockedForRecovery(assetID: request.asset.id, transactionID: blocked.id)
        }

        let currentState = try readSnapshot(at: targetURL)
        if let expected = request.expectedBaseSnapshot {
            guard currentState.snapshot.existed == expected.existed,
                  currentState.snapshot.sha256 == expected.sha256 else {
                await reportStep(
                    TaskStepUpdate(
                        sequence: 0,
                        status: .failed,
                        beforeHash: expected.sha256,
                        afterHash: currentState.snapshot.sha256,
                        detail: "Baseline changed on disk"
                    )
                )
                throw OsmiumError.baselineConflict(
                    expectedHash: expected.sha256,
                    actualHash: currentState.snapshot.sha256
                )
            }
        }
        await reportStep(TaskStepUpdate(sequence: 0, status: .completed, beforeHash: currentState.snapshot.sha256))

        // Step 1: Backup original content (or explicit absent state)
        await reportStep(TaskStepUpdate(sequence: 1, status: .running))
        try Task.checkCancellation()

        let existingVersions = try await context.versionStore.versions(for: request.asset.id)
        let parentVersionID = existingVersions.first?.id
        let isFirstBaseline = existingVersions.isEmpty

        let backupBlobDigest: String?
        if let beforeData = currentState.data {
            let blob = try await context.blobStore.store(data: beforeData)
            backupBlobDigest = blob.digest
        } else {
            backupBlobDigest = nil
        }

        let targetExisted = request.targetData != nil
        let targetBlobDigest: String?
        let targetBytes: Int64
        if let targetData = request.targetData {
            let blob = try await context.blobStore.store(data: targetData)
            targetBlobDigest = blob.digest
            targetBytes = blob.bytes
        } else {
            targetBlobDigest = nil
            targetBytes = 0
        }

        let backupManifest = VersionManifest(
            versionID: UUID(),
            assetID: request.asset.id,
            parentVersionID: parentVersionID,
            direction: backupDirection,
            taskID: taskID,
            note: request.note,
            entries: [
                VersionEntry(
                    relativePath: relativePath,
                    existed: currentState.snapshot.existed,
                    blobDigest: backupBlobDigest,
                    bytes: currentState.snapshot.bytes
                )
            ]
        )
        let backupVersion = try await context.versionStore.save(
            manifest: backupManifest,
            relativePath: relativePath,
            pinned: isFirstBaseline
        )
        await reportStep(TaskStepUpdate(sequence: 1, status: .completed, beforeHash: backupBlobDigest))

        // Step 2: Prepare durable journal (.prepared)
        await reportStep(TaskStepUpdate(sequence: 2, status: .running))
        try Task.checkCancellation()

        var journal = WriteTransactionJournal(
            taskID: taskID,
            assetID: request.asset.id,
            relativePath: relativePath,
            phase: .prepared,
            beforeExisted: currentState.snapshot.existed,
            beforeHash: currentState.snapshot.sha256,
            beforeBytes: currentState.snapshot.bytes,
            afterExisted: targetExisted,
            afterHash: targetBlobDigest,
            afterBytes: targetBytes,
            backupVersionID: backupVersion.id,
            backupBlobDigest: backupBlobDigest,
            targetBlobDigest: targetBlobDigest
        )
        try await context.journalStore.save(journal)
        await bindTransaction(journal.id)
        await reportStep(
            TaskStepUpdate(
                sequence: 2,
                status: .completed,
                beforeHash: journal.beforeHash,
                afterHash: journal.afterHash
            )
        )

        var enteredMutationPhase = false
        let permissions = currentState.permissions ?? request.defaultPermissions

        do {
            // Step 3: Apply write (.writing)
            await reportStep(TaskStepUpdate(sequence: 3, status: .running))
            try Task.checkCancellation()

            journal.phase = .writing
            journal.updatedAt = Date()
            try await context.journalStore.save(journal)
            enteredMutationPhase = true

            try lease.withAccess(to: targetURL) {
                // Re-verify baseline right before mutation.
                let fresh = try readRegularFile(at: targetURL)
                guard fresh.snapshot.existed == currentState.snapshot.existed,
                      fresh.snapshot.sha256 == currentState.snapshot.sha256 else {
                    throw OsmiumError.baselineConflict(
                        expectedHash: currentState.snapshot.sha256,
                        actualHash: fresh.snapshot.sha256
                    )
                }
                try performWrite(
                    data: request.targetData,
                    to: targetURL,
                    strategy: request.strategy,
                    preservePermissions: request.preservePermissions,
                    permissions: permissions
                )
            }
            await reportStep(TaskStepUpdate(sequence: 3, status: .completed, afterHash: targetBlobDigest))

            // Step 4: Independent reread & SHA-256 + semantic verification (.verifying)
            await reportStep(TaskStepUpdate(sequence: 4, status: .running))
            journal.phase = .verifying
            journal.updatedAt = Date()
            try await context.journalStore.save(journal)

            try Task.checkCancellation()
            let reread = try readSnapshot(at: targetURL)
            try Task.checkCancellation()

            if targetExisted {
                guard reread.snapshot.existed, let rereadData = reread.data else {
                    throw OsmiumError.verificationExistenceMismatch(expectedExisted: true, actualExisted: false)
                }
                let actualHash = TextDiffEngine.sha256Hex(rereadData)
                guard actualHash == targetBlobDigest, Int64(rereadData.count) == targetBytes else {
                    throw OsmiumError.verificationMismatch(expectedHash: targetBlobDigest, actualHash: actualHash)
                }
                if request.preservePermissions, let actualPermissions = reread.permissions,
                   actualPermissions != permissions {
                    throw SystemTweaksError.writeVerificationFailed(
                        "Permissions \(String(actualPermissions, radix: 8)) != expected \(String(permissions, radix: 8)) for \(targetURL.lastPathComponent)")
                }
                if let validator = request.postWriteValidator {
                    try validator(rereadData)
                }
            } else {
                if reread.snapshot.existed {
                    throw OsmiumError.verificationExistenceMismatch(expectedExisted: false, actualExisted: true)
                }
                if let validator = request.postWriteValidator {
                    try validator(nil)
                }
            }
            await reportStep(
                TaskStepUpdate(
                    sequence: 4,
                    status: .completed,
                    beforeHash: journal.beforeHash,
                    afterHash: journal.afterHash
                )
            )

            // Step 5: Commit version & finalize journal (.completed)
            await reportStep(TaskStepUpdate(sequence: 5, status: .running))
            let commitManifest = VersionManifest(
                versionID: UUID(),
                assetID: request.asset.id,
                parentVersionID: backupVersion.id,
                direction: commitDirection,
                taskID: taskID,
                note: request.note,
                entries: [
                    VersionEntry(
                        relativePath: relativePath,
                        existed: targetExisted,
                        blobDigest: targetBlobDigest,
                        bytes: targetBytes
                    )
                ]
            )
            let committedVersion = try await context.versionStore.save(
                manifest: commitManifest,
                relativePath: relativePath,
                pinned: false
            )
            journal.phase = .completed
            journal.updatedAt = Date()
            try await context.journalStore.save(journal)
            await reportStep(TaskStepUpdate(sequence: 5, status: .completed, afterHash: journal.afterHash))

            return WriteReceipt(
                taskID: taskID,
                transactionID: journal.id,
                backupVersionID: backupVersion.id,
                committedVersionID: committedVersion.id,
                verifiedExisted: targetExisted,
                verifiedHash: targetBlobDigest,
                verifiedBytes: targetBytes
            )
        } catch {
            if !enteredMutationPhase {
                journal.phase = .failed
                journal.errorMessage = error.localizedDescription
                journal.updatedAt = Date()
                try? await context.journalStore.save(journal)
                await reportStep(TaskStepUpdate(sequence: 3, status: .failed, detail: error.localizedDescription))
                throw error
            }

            journal.phase = .rollingBack
            journal.errorMessage = error.localizedDescription
            journal.updatedAt = Date()
            try? await context.journalStore.save(journal)

            do {
                let rollbackJournal = journal
                try await Task<Void, Error> { [self] in
                    try await self.performVerifiedRollback(
                        journal: rollbackJournal,
                        targetURL: targetURL,
                        strategy: request.strategy,
                        preservePermissions: request.preservePermissions,
                        permissions: permissions
                    )
                }.value
                journal.phase = .failed
                journal.updatedAt = Date()
                try? await context.journalStore.save(journal)
                await reportStep(
                    TaskStepUpdate(
                        sequence: 4,
                        status: .failed,
                        detail: "Rolled back: \(error.localizedDescription)"
                    )
                )
            } catch let rollbackError {
                journal.needsManualResolution = true
                journal.errorMessage = "Rollback failed: \(rollbackError.localizedDescription)"
                journal.updatedAt = Date()
                try? await context.journalStore.save(journal)
                await reportStep(
                    TaskStepUpdate(
                        sequence: 4,
                        status: .failed,
                        detail: journal.errorMessage
                    )
                )
                throw OsmiumError.rollbackFailed(
                    originalError: error.localizedDescription,
                    rollbackError: rollbackError.localizedDescription
                )
            }

            throw error
        }
    }

    private func performVerifiedRollback(
        journal: WriteTransactionJournal,
        targetURL: URL,
        strategy: AuthorizedWriteStrategy,
        preservePermissions: Bool,
        permissions: Int
    ) async throws {
        let current = try readSnapshot(at: targetURL)
        if journal.matchesBefore(current.snapshot) {
            return
        }
        let restoreData: Data?
        if journal.beforeExisted {
            guard let digest = journal.backupBlobDigest else {
                throw OsmiumError.blobMissing(journal.backupVersionID.uuidString)
            }
            restoreData = try await context.blobStore.read(digest: digest)
        } else {
            restoreData = nil
        }

        try lease.withAccess(to: targetURL) {
            try performWrite(
                data: restoreData,
                to: targetURL,
                strategy: strategy,
                preservePermissions: preservePermissions,
                permissions: permissions
            )
        }

        let verified = try readSnapshot(at: targetURL)
        guard journal.matchesBefore(verified.snapshot) else {
            throw OsmiumError.verificationMismatch(
                expectedHash: journal.beforeHash,
                actualHash: verified.snapshot.sha256
            )
        }
    }

    private func readRegularFile(at url: URL) throws -> (snapshot: FileSnapshot, data: Data?, permissions: Int?) {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT {
                return (.absent, nil, nil)
            }
            throw SystemTweaksError.ioFailed("open(\(url.lastPathComponent)) failed: \(String(cString: strerror(errno)))")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw SystemTweaksError.ioFailed("Target is not a regular file: \(url.lastPathComponent)")
        }
        var data = Data()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            data.append(chunk)
        }
        let perms = Int(info.st_mode & 0o777)
        let snapshot = FileSnapshot(
            existed: true,
            sha256: TextDiffEngine.sha256Hex(data),
            bytes: Int64(data.count)
        )
        return (snapshot, data, perms)
    }

    private func performWrite(
        data: Data?,
        to targetURL: URL,
        strategy: AuthorizedWriteStrategy,
        preservePermissions: Bool,
        permissions: Int
    ) throws {
        if let writeOverride {
            try writeOverride(targetURL, data)
            return
        }
        let fm = FileManager()
        guard let data else {
            if fm.fileExists(atPath: targetURL.path) {
                try fm.removeItem(at: targetURL)
            }
            return
        }

        let parentDir = targetURL.deletingLastPathComponent()
        switch strategy {
        case .atomicReplace:
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            try AtomicFileIO.writeAtomically(data, to: targetURL)
            if preservePermissions {
                try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: targetURL.path)
            }
        case .inPlace:
            if !fm.fileExists(atPath: targetURL.path) {
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                guard fm.createFile(atPath: targetURL.path, contents: nil) else {
                    throw SystemTweaksError.ioFailed("Failed to create \(targetURL.lastPathComponent)")
                }
            }
            let handle = try FileHandle(forWritingTo: targetURL)
            defer { try? handle.close() }
            // Write first, truncate after (upstream order): truncating
            // first zeroes a system plist if the write then fails.
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: data)
            try handle.truncate(atOffset: UInt64(data.count))
            try handle.synchronize()
            if preservePermissions {
                try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: targetURL.path)
            }
        }
    }
}
