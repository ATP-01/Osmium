import Darwin
import Foundation

/// High-level file mutation engine implementing cross-directory copy/move conflict policies,
/// two-phase directory merging with rollback (`wq_move_batch_merging` / `wq_merge_tree`),
/// SQLite database family protection, identity-verified chmod/immutable flags (`wq_chmod_expecting`),
/// and POSIX extended attributes, composed with Osmium's transaction and version stores.
public final class FileMutationEngine: FileMutationEngineProtocol, Sendable {
    private let protectedRoots: Set<String>
    private let backupStorageRoot: String?

    public init(
        protectedRoots: Set<String> = [
            "/private/var/mobile/Containers",
            "/private/var/mobile/Containers/Data",
            "/private/var/mobile/Containers/Data/Application",
            "/private/var/mobile/Containers/Shared/AppGroup",
            "/private/var/containers"
        ],
        backupStorageRoot: String? = nil
    ) {
        self.protectedRoots = Set(protectedRoots.map { POSIXFileHelpers.canonicalVarPath($0) })
        self.backupStorageRoot = backupStorageRoot.map { POSIXFileHelpers.canonicalVarPath($0) }
    }

    // MARK: - Identity & Protection

    public func itemIdentity(at rawPath: String) throws -> FileIdentity {
        let path = POSIXFileHelpers.canonicalVarPath(rawPath)
        guard POSIXFileHelpers.isValidAbsolutePathGrammar(path) else {
            throw FileOperationError.invalidPath(rawPath)
        }
        let (st, err) = POSIXFileHelpers.lstatItemWithErrno(at: path)
        guard let st else {
            throw POSIXFileHelpers.mapErrno(err, path: path)
        }
        return POSIXFileHelpers.identity(from: st)
    }

    public func versionStamp(at rawPath: String) throws -> FileVersionStamp {
        let path = POSIXFileHelpers.canonicalVarPath(rawPath)
        let (st, err) = POSIXFileHelpers.lstatItemWithErrno(at: path)
        guard let st else {
            throw POSIXFileHelpers.mapErrno(err, path: path)
        }
        return POSIXFileHelpers.versionStamp(from: st)
    }

    private func isBackupStorage(_ path: String) -> Bool {
        guard let backupStorageRoot else { return false }
        return POSIXFileHelpers.isDescendant(path, of: backupStorageRoot)
    }

    private func holdsBackupStorage(_ path: String) -> Bool {
        guard let backupStorageRoot else { return false }
        return POSIXFileHelpers.isDescendant(backupStorageRoot, of: path)
    }

    private func isProtectedPath(_ path: String) -> Bool {
        let canonical = POSIXFileHelpers.canonicalVarPath(path)
        if protectedRoots.contains(canonical) {
            return true
        }
        return holdsBackupStorage(canonical)
    }

    // MARK: - Batch Move & Merging (`wq_move_batch_merging`)

    public func moveBatch(
        items: [FileMutationItemRequest],
        toDirectory rawDestinationDirectory: String,
        conflictPolicy: FileConflictPolicy = .fail,
        transactionContext: FileTransactionContext? = nil
    ) async throws -> FileBatchMutationReport {
        let destDir = POSIXFileHelpers.canonicalVarPath(rawDestinationDirectory)
        guard POSIXFileHelpers.isValidAbsolutePathGrammar(destDir) else {
            throw FileOperationError.invalidPath(rawDestinationDirectory)
        }
        guard let destStat = POSIXFileHelpers.lstatItem(at: destDir),
              POSIXFileHelpers.isDirectory(destStat.st_mode) else {
            throw FileOperationError.itemNotFound(destDir)
        }
        if isBackupStorage(destDir) {
            throw FileOperationError.protectedPath(destDir)
        }

        let orderedIndices = SQLiteFamilyHelper.orderedIndices(for: items.map(\.sourcePath))
        var outcomesByIndex = [Int: FileBatchItemOutcome]()
        var stoppedFamilies: [String: FileOperationError] = [:]
        var movedFamilyNames: [String: String] = [:]
        var claimed = Set<String>()
        var replacedTotal = 0
        var keptDirectories: [String] = []
        var transactionIDs: [UUID] = []
        var backupVersionIDs: [UUID] = []
        var firstError: FileOperationError?

        for idx in orderedIndices {
            try Task.checkCancellation()
            let request = items[idx]
            let source = POSIXFileHelpers.canonicalVarPath(request.sourcePath)
            let family = SQLiteFamilyHelper.familyKey(for: source)

            if let familyFailure = stoppedFamilies[family] {
                let err = FileOperationError.sqliteFamilyConflict(
                    "Skipped \(POSIXFileHelpers.lastPathComponent(of: source)) because another member of its SQLite family failed: \(familyFailure.localizedDescription)"
                )
                outcomesByIndex[idx] = FileBatchItemOutcome(
                    sourcePath: source,
                    destinationPath: nil,
                    status: .failed,
                    error: err
                )
                if firstError == nil { firstError = err }
                continue
            }

            do {
                let effectivePolicy: FileConflictPolicy
                if request.mergeIfDirectory {
                    effectivePolicy = .merge
                } else {
                    effectivePolicy = conflictPolicy
                }

                let outcome = try await moveSingleItem(
                    source: source,
                    expectedIdentity: request.expectedIdentity,
                    destDir: destDir,
                    conflictPolicy: effectivePolicy,
                    claimed: &claimed,
                    movedFamilyNames: &movedFamilyNames,
                    transactionIDs: &transactionIDs,
                    backupVersionIDs: &backupVersionIDs,
                    transactionContext: transactionContext
                )
                outcomesByIndex[idx] = outcome
                replacedTotal += outcome.replacedCount
                if outcome.keptInSource {
                    keptDirectories.append(source)
                }
            } catch let opError as FileOperationError {
                stoppedFamilies[family] = opError
                outcomesByIndex[idx] = FileBatchItemOutcome(
                    sourcePath: source,
                    destinationPath: nil,
                    status: .failed,
                    error: opError
                )
                if firstError == nil { firstError = opError }
            } catch {
                let wrapped = FileOperationError.ioFailed(path: source, errno: errno, message: error.localizedDescription)
                stoppedFamilies[family] = wrapped
                outcomesByIndex[idx] = FileBatchItemOutcome(
                    sourcePath: source,
                    destinationPath: nil,
                    status: .failed,
                    error: wrapped
                )
                if firstError == nil { firstError = wrapped }
            }
        }

        let orderedOutcomes = (0..<items.count).compactMap { outcomesByIndex[$0] }
        let succeededCount = orderedOutcomes.filter { $0.status == .succeeded || $0.status == .merged }.count
        let skippedCount = orderedOutcomes.filter { $0.status == .skipped }.count
        let failedCount = orderedOutcomes.filter { $0.status == .failed }.count

        return FileBatchMutationReport(
            outcomes: orderedOutcomes,
            succeededCount: succeededCount,
            failedCount: failedCount,
            skippedCount: skippedCount,
            replacedCount: replacedTotal,
            keptSourceDirectories: keptDirectories,
            transactionIDs: transactionIDs,
            backupVersionIDs: backupVersionIDs,
            firstError: firstError
        )
    }

    private func validateMoveEligibility(source: String, destDir: String) throws -> stat {
        guard POSIXFileHelpers.isValidAbsolutePathGrammar(source) else {
            throw FileOperationError.invalidPath(source)
        }
        let sourceName = POSIXFileHelpers.lastPathComponent(of: source)
        guard !sourceName.isEmpty, sourceName != "/" else {
            throw FileOperationError.invalidPath(source)
        }
        if POSIXFileHelpers.parentPath(of: source) == destDir {
            throw FileOperationError.invalidPath("Source is already inside destination directory: \(source)")
        }
        if POSIXFileHelpers.isDescendant(destDir, of: source) {
            throw FileOperationError.protectedPath("Cannot move a directory into itself: \(source)")
        }
        if isBackupStorage(source) || isProtectedPath(source) {
            throw FileOperationError.protectedPath(source)
        }
        let destCandidate = POSIXFileHelpers.appendingComponent(sourceName, to: destDir)
        if isBackupStorage(destCandidate) {
            throw FileOperationError.protectedPath(destCandidate)
        }
        let (srcStat, err) = POSIXFileHelpers.lstatItemWithErrno(at: source)
        guard let srcStat else {
            throw POSIXFileHelpers.mapErrno(err, path: source)
        }
        if SQLiteFamilyHelper.isCompanion(sourceName) {
            if let refusal = SQLiteFamilyHelper.familyLockRefusal(for: destCandidate) {
                throw FileOperationError.sqliteFamilyConflict(refusal)
            }
        }
        if let lockRefusal = SQLiteFamilyHelper.familyLockRefusal(for: source) {
            throw FileOperationError.sqliteFamilyConflict(lockRefusal)
        }
        if let pendingRefusal = SQLiteFamilyHelper.pendingRefusal(for: source) {
            throw FileOperationError.sqliteFamilyConflict(pendingRefusal)
        }
        return srcStat
    }

    private func moveSingleItem(
        source: String,
        expectedIdentity: FileIdentity?,
        destDir: String,
        conflictPolicy: FileConflictPolicy,
        claimed: inout Set<String>,
        movedFamilyNames: inout [String: String],
        transactionIDs: inout [UUID],
        backupVersionIDs: inout [UUID],
        transactionContext: FileTransactionContext?
    ) async throws -> FileBatchItemOutcome {
        let srcStat = try validateMoveEligibility(source: source, destDir: destDir)
        guard POSIXFileHelpers.identityMatches(expectedIdentity, stat: srcStat) else {
            throw FileOperationError.identityChanged(source)
        }

        let sourceName = POSIXFileHelpers.lastPathComponent(of: source)
        let family = SQLiteFamilyHelper.familyKey(for: source)
        let initialDestination = POSIXFileHelpers.appendingComponent(sourceName, to: destDir)
        let existingDestStat = POSIXFileHelpers.lstatItem(at: initialDestination)

        // Check if destination already exists and resolve conflict according to policy
        if let existingDestStat {
            switch conflictPolicy {
            case .fail:
                throw FileOperationError.alreadyExists(initialDestination)

            case .skip:
                return FileBatchItemOutcome(
                    sourcePath: source,
                    destinationPath: initialDestination,
                    status: .skipped
                )

            case .rename:
                let resolvedName: String
                if SQLiteFamilyHelper.isCompanion(sourceName),
                   let movedBase = movedFamilyNames[family],
                   let suffix = SQLiteFamilyHelper.companionSuffix(for: sourceName) {
                    resolvedName = movedBase + suffix
                } else if POSIXFileHelpers.isRegularFile(srcStat.st_mode), !SQLiteFamilyHelper.isCompanion(sourceName) {
                    guard let candidate = SQLiteFamilyHelper.freeFamilyName(in: destDir, preferredName: sourceName, claimed: &claimed) else {
                        throw FileOperationError.alreadyExists(initialDestination)
                    }
                    resolvedName = candidate
                } else {
                    guard let candidate = SQLiteFamilyHelper.freeName(in: destDir, preferredName: sourceName, claimed: &claimed) else {
                        throw FileOperationError.alreadyExists(initialDestination)
                    }
                    resolvedName = candidate
                }
                let finalDest = POSIXFileHelpers.appendingComponent(resolvedName, to: destDir)
                try moveEntryExclusive(source: source, destination: finalDest, expectedIdentity: expectedIdentity ?? POSIXFileHelpers.identity(from: srcStat))
                if !SQLiteFamilyHelper.isCompanion(sourceName) {
                    movedFamilyNames[family] = resolvedName
                }
                return FileBatchItemOutcome(
                    sourcePath: source,
                    destinationPath: finalDest,
                    status: .succeeded
                )

            case .replace:
                if POSIXFileHelpers.isDirectory(srcStat.st_mode) || POSIXFileHelpers.isDirectory(existingDestStat.st_mode) {
                    if POSIXFileHelpers.isDirectory(srcStat.st_mode) && POSIXFileHelpers.isDirectory(existingDestStat.st_mode) {
                        // Replace directory by merging or replacing tree cleanly with rollback
                        let mergeResult = try await mergeDirectories(
                            srcDir: source,
                            dstDir: initialDestination,
                            moving: true,
                            expectedIdentity: expectedIdentity,
                            transactionContext: transactionContext
                        )
                        transactionIDs.append(contentsOf: mergeResult.transactionIDs)
                        backupVersionIDs.append(contentsOf: mergeResult.backupVersionIDs)
                        return FileBatchItemOutcome(
                            sourcePath: source,
                            destinationPath: initialDestination,
                            status: .merged,
                            replacedCount: mergeResult.replacedCount,
                            keptInSource: mergeResult.keptInSource
                        )
                    }
                    throw FileOperationError.typeMismatch(source: source, destination: initialDestination)
                }

                // Regular file replace with Osmium transaction + version backup
                let txResult = try await replaceRegularFileMoving(
                    source: source,
                    destination: initialDestination,
                    expectedIdentity: expectedIdentity ?? POSIXFileHelpers.identity(from: srcStat),
                    transactionContext: transactionContext
                )
                if let txID = txResult.transactionID { transactionIDs.append(txID) }
                if let backupID = txResult.backupVersionID { backupVersionIDs.append(backupID) }
                return FileBatchItemOutcome(
                    sourcePath: source,
                    destinationPath: initialDestination,
                    status: .succeeded,
                    replacedCount: 1
                )

            case .merge:
                if POSIXFileHelpers.isDirectory(srcStat.st_mode) && POSIXFileHelpers.isDirectory(existingDestStat.st_mode) {
                    let mergeResult = try await mergeDirectories(
                        srcDir: source,
                        dstDir: initialDestination,
                        moving: true,
                        expectedIdentity: expectedIdentity,
                        transactionContext: transactionContext
                    )
                    transactionIDs.append(contentsOf: mergeResult.transactionIDs)
                    backupVersionIDs.append(contentsOf: mergeResult.backupVersionIDs)
                    return FileBatchItemOutcome(
                        sourcePath: source,
                        destinationPath: initialDestination,
                        status: .merged,
                        replacedCount: mergeResult.replacedCount,
                        keptInSource: mergeResult.keptInSource
                    )
                } else if POSIXFileHelpers.isRegularFile(srcStat.st_mode) && POSIXFileHelpers.isRegularFile(existingDestStat.st_mode) {
                    let txResult = try await replaceRegularFileMoving(
                        source: source,
                        destination: initialDestination,
                        expectedIdentity: expectedIdentity ?? POSIXFileHelpers.identity(from: srcStat),
                        transactionContext: transactionContext
                    )
                    if let txID = txResult.transactionID { transactionIDs.append(txID) }
                    if let backupID = txResult.backupVersionID { backupVersionIDs.append(backupID) }
                    return FileBatchItemOutcome(
                        sourcePath: source,
                        destinationPath: initialDestination,
                        status: .succeeded,
                        replacedCount: 1
                    )
                } else {
                    throw FileOperationError.typeMismatch(source: source, destination: initialDestination)
                }
            }
        }

        // No destination conflict: if companion's DB was renamed in this batch, follow it.
        var destination = initialDestination
        if SQLiteFamilyHelper.isCompanion(sourceName),
           let movedBase = movedFamilyNames[family],
           let suffix = SQLiteFamilyHelper.companionSuffix(for: sourceName) {
            destination = POSIXFileHelpers.appendingComponent(movedBase + suffix, to: destDir)
        } else {
            claimed.insert(sourceName.lowercased())
        }

        try moveEntryExclusive(
            source: source,
            destination: destination,
            expectedIdentity: expectedIdentity ?? POSIXFileHelpers.identity(from: srcStat)
        )
        if !SQLiteFamilyHelper.isCompanion(sourceName) {
            movedFamilyNames[family] = POSIXFileHelpers.lastPathComponent(of: destination)
        }
        return FileBatchItemOutcome(
            sourcePath: source,
            destinationPath: destination,
            status: .succeeded
        )
    }

    /// Exclusive move (`renameatx_np` with `RENAME_EXCL`), falling back to staged copy+verify+unlink on `EXDEV`.
    private func moveEntryExclusive(
        source: String,
        destination: String,
        expectedIdentity: FileIdentity?
    ) throws {
        let srcParent = POSIXFileHelpers.parentPath(of: source)
        let dstParent = POSIXFileHelpers.parentPath(of: destination)
        let srcLeaf = POSIXFileHelpers.lastPathComponent(of: source)
        let dstLeaf = POSIXFileHelpers.lastPathComponent(of: destination)

        let (fromFD, fromErr) = POSIXFileHelpers.openDirectoryNoFollow(at: srcParent)
        guard fromFD >= 0 else { throw POSIXFileHelpers.mapErrno(fromErr, path: srcParent) }
        defer { Darwin.close(fromFD) }

        let (toFD, toErr) = POSIXFileHelpers.openDirectoryNoFollow(at: dstParent)
        guard toFD >= 0 else { throw POSIXFileHelpers.mapErrno(toErr, path: dstParent) }
        defer { Darwin.close(toFD) }

        let (before, beforeErr) = POSIXFileHelpers.fstatatNoFollow(dirFD: fromFD, name: srcLeaf)
        guard let before else { throw POSIXFileHelpers.mapErrno(beforeErr, path: source) }
        guard POSIXFileHelpers.identityMatches(expectedIdentity, stat: before) else {
            throw FileOperationError.identityChanged(source)
        }

        let rc: Int32 = srcLeaf.withCString { cSrc in
            dstLeaf.withCString { cDst in
                Darwin.renameatx_np(fromFD, cSrc, toFD, cDst, UInt32(RENAME_EXCL))
            }
        }
        if rc == 0 {
            _ = POSIXFileHelpers.syncDirectory(fd: toFD)
            _ = POSIXFileHelpers.syncDirectory(fd: fromFD)
            return
        }

        let err = errno
        if err == EXDEV {
            // Cross-volume fallback: staged copy then remove original
            if POSIXFileHelpers.isRegularFile(before.st_mode) {
                let (copiedHash, copiedBytes) = try POSIXFileHelpers.copyRegularFileStaged(
                    from: source,
                    to: destination,
                    allowReplace: false,
                    preserveXattrs: true
                )
                let (verifiedHash, verifiedBytes) = try POSIXFileHelpers.sha256OfFile(at: destination)
                guard copiedHash == verifiedHash && copiedBytes == verifiedBytes else {
                    _ = destination.withCString { Darwin.unlink($0) }
                    throw FileOperationError.ioFailed(path: destination, errno: EIO, message: "Cross-volume copy verification failed")
                }
                if srcLeaf.withCString({ Darwin.unlinkat(fromFD, $0, 0) }) != 0 {
                    throw POSIXFileHelpers.mapErrno(errno, path: source)
                }
                _ = POSIXFileHelpers.syncDirectory(fd: fromFD)
                return
            } else if POSIXFileHelpers.isDirectory(before.st_mode) {
                try copyTreeNew(from: source, to: destination)
                try FileManager().removeItem(atPath: source)
                return
            }
        }
        throw POSIXFileHelpers.mapErrno(err, path: destination)
    }

    private func replaceRegularFileMoving(
        source: String,
        destination: String,
        expectedIdentity: FileIdentity,
        transactionContext: FileTransactionContext?
    ) async throws -> (transactionID: UUID?, backupVersionID: UUID?) {
        try await FileTransactionBridge.withOptionalAssetLock(for: destination, context: transactionContext) {
            let srcStat = POSIXFileHelpers.lstatItem(at: source)
            guard let srcStat, POSIXFileHelpers.identityMatches(expectedIdentity, stat: srcStat) else {
                throw FileOperationError.identityChanged(source)
            }
            let srcVersion = POSIXFileHelpers.versionStamp(from: srcStat)
            let (expectedHash, expectedBytes) = try POSIXFileHelpers.sha256OfFile(at: source)

            var prepared = try await FileTransactionBridge.prepareMutation(
                at: destination,
                expectedAfterExisted: true,
                expectedAfterDigest: expectedHash,
                expectedAfterBytes: expectedBytes,
                backupDirection: .preWriteBackup,
                context: transactionContext
            )

            await FileTransactionBridge.markWriting(&prepared, context: transactionContext)

            // Back up existing destination to a temp rollback copy before overwriting
            let rollbackTemp = POSIXFileHelpers.appendingComponent(
                ".osmium-rollback-\(UUID().uuidString)",
                to: POSIXFileHelpers.parentPath(of: destination)
            )
            defer { _ = rollbackTemp.withCString { Darwin.unlink($0) } }
            _ = try POSIXFileHelpers.copyRegularFileStaged(
                from: destination,
                to: rollbackTemp,
                allowReplace: false,
                preserveXattrs: true
            )

            do {
                let (writtenHash, writtenBytes) = try POSIXFileHelpers.copyRegularFileStaged(
                    from: source,
                    to: destination,
                    allowReplace: true,
                    preserveXattrs: true
                )
                guard writtenHash == expectedHash && writtenBytes == expectedBytes else {
                    throw FileOperationError.ioFailed(path: destination, errno: EIO, message: "Verification mismatch after replace")
                }

                // Remove source only if unchanged
                if let currentSrc = POSIXFileHelpers.lstatItem(at: source),
                   POSIXFileHelpers.versionStamp(from: currentSrc) == srcVersion {
                    if source.withCString({ Darwin.unlink($0) }) != 0 {
                        throw POSIXFileHelpers.mapErrno(errno, path: source)
                    }
                    _ = POSIXFileHelpers.syncDirectory(at: POSIXFileHelpers.parentPath(of: source))
                }

                _ = try await FileTransactionBridge.commitMutation(
                    &prepared,
                    finalExisted: true,
                    commitDirection: .postWriteCommit,
                    context: transactionContext
                )
                return (prepared?.journal?.id, prepared?.backupVersionID)
            } catch {
                // Rollback destination from rollbackTemp
                do {
                    _ = try POSIXFileHelpers.copyRegularFileStaged(
                        from: rollbackTemp,
                        to: destination,
                        allowReplace: true,
                        preserveXattrs: true
                    )
                    await FileTransactionBridge.markFailed(&prepared, error: error, needsManualResolution: false, context: transactionContext)
                } catch let rollbackError {
                    await FileTransactionBridge.markFailed(&prepared, error: rollbackError, needsManualResolution: true, context: transactionContext)
                    throw FileOperationError.rollbackFailed(
                        original: error.localizedDescription,
                        rollback: rollbackError.localizedDescription
                    )
                }
                throw error
            }
        }
    }

    // MARK: - Two-Phase Directory Merge & Rollback (`wq_merge_tree` / `wq_move_merging`)

    private struct MergePlan {
        var moving: Bool
        var newFolders: [(source: String, destination: String)] = []
        var newFiles: [(source: String, destination: String)] = []
        var newLinks: [(target: String, destination: String)] = []
        var replacements: [(source: String, destination: String, destVersion: FileVersionStamp)] = []
        var emptiedCompanions: [(destination: String, destVersion: FileVersionStamp)] = []
        var renames: [(source: String, destination: String, identity: FileIdentity)] = []
        var spentSources: [(source: String, version: FileVersionStamp)] = []
        var spentFolders: [(source: String, identity: FileIdentity)] = []
        var estimatedBytes: UInt64 = 0
        var skippedCount: Int = 0
    }

    private enum MergeUndoAction {
        case removeCreated(path: String, identity: FileIdentity)
        case restoreReplaced(destination: String, backupPath: String)
        case moveBack(currentPath: String, originalPath: String, identity: FileIdentity)
    }

    private struct MergeOutcome {
        let replacedCount: Int
        let keptInSource: Bool
        let transactionIDs: [UUID]
        let backupVersionIDs: [UUID]
    }

    public func mergeTree(
        from rawSourceDir: String,
        into rawDestDir: String,
        transactionContext: FileTransactionContext? = nil
    ) async throws -> (replacedCount: Int, backupVersionIDs: [UUID]) {
        let outcome = try await mergeDirectories(
            srcDir: POSIXFileHelpers.canonicalVarPath(rawSourceDir),
            dstDir: POSIXFileHelpers.canonicalVarPath(rawDestDir),
            moving: false,
            expectedIdentity: nil,
            transactionContext: transactionContext
        )
        return (outcome.replacedCount, outcome.backupVersionIDs)
    }

    private func planMergeFolder(srcDir: String, dstDir: String, plan: inout MergePlan) throws {
        let names = try POSIXFileHelpers.listDirectoryNames(at: srcDir)
        let incomingLower = Set(names.map { $0.lowercased() })
        let sources = names.map { POSIXFileHelpers.appendingComponent($0, to: srcDir) }

        for idx in SQLiteFamilyHelper.orderedIndices(for: sources) {
            let src = sources[idx]
            let name = POSIXFileHelpers.lastPathComponent(of: src)
            let dst = POSIXFileHelpers.appendingComponent(name, to: dstDir)

            let (ss, sErr) = POSIXFileHelpers.lstatItemWithErrno(at: src)
            guard let ss else { throw POSIXFileHelpers.mapErrno(sErr, path: src) }

            if name == POSIXFileHelpers.containerMetadataPlistName ||
                !(POSIXFileHelpers.isRegularFile(ss.st_mode) || POSIXFileHelpers.isDirectory(ss.st_mode) || POSIXFileHelpers.isSymlink(ss.st_mode)) {
                plan.skippedCount += 1
                continue
            }
            if plan.moving && (isBackupStorage(src) || isBackupStorage(dst)) {
                throw FileOperationError.protectedPath(dst)
            }

            let ds = POSIXFileHelpers.lstatItem(at: dst)
            if let ds, (ss.st_mode & S_IFMT) != (ds.st_mode & S_IFMT) {
                throw FileOperationError.typeMismatch(source: src, destination: dst)
            }

            if POSIXFileHelpers.isSymlink(ss.st_mode) {
                guard let target = POSIXFileHelpers.readLinkTarget(at: src) else {
                    throw POSIXFileHelpers.mapErrno(errno, path: src)
                }
                if ds != nil, POSIXFileHelpers.readLinkTarget(at: dst) != target {
                    throw FileOperationError.typeMismatch(source: src, destination: dst)
                }
                if plan.moving {
                    if ds != nil {
                        plan.spentSources.append((src, POSIXFileHelpers.versionStamp(from: ss)))
                    } else {
                        plan.renames.append((src, dst, POSIXFileHelpers.identity(from: ss)))
                    }
                } else if ds == nil {
                    plan.newLinks.append((target, dst))
                }
                continue
            }

            if POSIXFileHelpers.isDirectory(ss.st_mode) {
                if ds == nil {
                    if plan.moving {
                        plan.renames.append((src, dst, POSIXFileHelpers.identity(from: ss)))
                    } else {
                        plan.newFolders.append((src, dst))
                        plan.estimatedBytes &+= POSIXFileHelpers.measureDirectoryTreeBytes(at: src)
                    }
                    continue
                }
                try planMergeFolder(srcDir: src, dstDir: dst, plan: &plan)
                if plan.moving {
                    plan.spentFolders.append((src, POSIXFileHelpers.identity(from: ss)))
                }
                continue
            }

            // Regular file
            if plan.moving {
                if let refusal = SQLiteFamilyHelper.familyLockRefusal(for: src) {
                    throw FileOperationError.sqliteFamilyConflict(refusal)
                }
                if let ds, POSIXFileHelpers.sameObject(ss, ds) {
                    plan.spentSources.append((src, POSIXFileHelpers.versionStamp(from: ss)))
                    continue
                }
            }

            if SQLiteFamilyHelper.isCompanion(name) {
                if let refusal = SQLiteFamilyHelper.importRefusal(destinationPath: dst, incomingLowercasedNames: incomingLower) {
                    throw FileOperationError.sqliteFamilyConflict(refusal)
                }
            } else {
                for suffix in SQLiteFamilyHelper.dataCompanionSuffixes {
                    let companion = name + suffix
                    if incomingLower.contains(companion.lowercased()) { continue }
                    let side = POSIXFileHelpers.appendingComponent(companion, to: dstDir)
                    if let cs = POSIXFileHelpers.lstatItem(at: side),
                       POSIXFileHelpers.isRegularFile(cs.st_mode),
                       SQLiteFamilyHelper.companionHoldsChanges(at: side, size: cs.st_size) {
                        if let refusal = SQLiteFamilyHelper.familyLockRefusal(for: side) {
                            throw FileOperationError.sqliteFamilyConflict(refusal)
                        }
                        plan.emptiedCompanions.append((side, POSIXFileHelpers.versionStamp(from: cs)))
                        plan.estimatedBytes &+= UInt64(max(0, cs.st_size))
                    }
                }
            }

            if ds == nil && plan.moving {
                plan.renames.append((src, dst, POSIXFileHelpers.identity(from: ss)))
                continue
            }
            plan.estimatedBytes &+= UInt64(max(0, ss.st_size))
            if ds == nil {
                plan.newFiles.append((src, dst))
                continue
            }
            if let refusal = SQLiteFamilyHelper.familyLockRefusal(for: dst) {
                throw FileOperationError.sqliteFamilyConflict(refusal)
            }
            plan.replacements.append((src, dst, POSIXFileHelpers.versionStamp(from: ds!)))
            if plan.moving {
                plan.spentSources.append((src, POSIXFileHelpers.versionStamp(from: ss)))
            }
            plan.estimatedBytes &+= UInt64(max(0, ds!.st_size))
        }
    }

    private func mergeDirectories(
        srcDir: String,
        dstDir: String,
        moving: Bool,
        expectedIdentity: FileIdentity?,
        transactionContext: FileTransactionContext?
    ) async throws -> MergeOutcome {
        if isBackupStorage(dstDir) {
            throw FileOperationError.protectedPath(dstDir)
        }
        guard POSIXFileHelpers.isValidAbsolutePathGrammar(srcDir),
              POSIXFileHelpers.isValidAbsolutePathGrammar(dstDir),
              srcDir != dstDir,
              !POSIXFileHelpers.isDescendant(srcDir, of: dstDir),
              !POSIXFileHelpers.isDescendant(dstDir, of: srcDir) else {
            throw FileOperationError.invalidPath("Source and destination trees overlap or are invalid")
        }
        guard let ss = POSIXFileHelpers.lstatItem(at: srcDir),
              let ds = POSIXFileHelpers.lstatItem(at: dstDir),
              POSIXFileHelpers.isDirectory(ss.st_mode),
              POSIXFileHelpers.isDirectory(ds.st_mode),
              !POSIXFileHelpers.sameObject(ss, ds) else {
            throw FileOperationError.invalidPath("Cannot open distinct source and destination directories")
        }
        guard POSIXFileHelpers.identityMatches(expectedIdentity, stat: ss) else {
            throw FileOperationError.identityChanged(srcDir)
        }

        // Phase 1: Full pre-flight plan before any write
        var plan = MergePlan(moving: moving)
        try planMergeFolder(srcDir: srcDir, dstDir: dstDir, plan: &plan)
        if moving {
            plan.spentFolders.append((srcDir, POSIXFileHelpers.identity(from: ss)))
        }
        if let avail = POSIXFileHelpers.availableDiskBytes(at: dstDir), plan.estimatedBytes > avail {
            throw FileOperationError.ioFailed(path: dstDir, errno: ENOSPC, message: "Not enough free disk space for merge")
        }

        // Scratch directory for rollback backups & empty file
        let scratchDir = FileManager().temporaryDirectory
            .appendingPathComponent("osmium-merge-\(UUID().uuidString)", isDirectory: true)
            .path
        try FileManager().createDirectory(atPath: scratchDir, withIntermediateDirectories: true)
        defer { try? FileManager().removeItem(atPath: scratchDir) }

        let emptyFilePath = POSIXFileHelpers.appendingComponent("empty", to: scratchDir)
        if !plan.emptiedCompanions.isEmpty {
            _ = FileManager().createFile(atPath: emptyFilePath, contents: Data())
        }

        var undoLog: [MergeUndoAction] = []
        var transactionIDs: [UUID] = []
        var backupVersionIDs: [UUID] = []
        var backupCounter = 0

        func backupDestinationForRollback(_ destination: String) throws -> String {
            backupCounter += 1
            let backupFile = POSIXFileHelpers.appendingComponent("bak-\(backupCounter)", to: scratchDir)
            _ = try POSIXFileHelpers.copyRegularFileStaged(
                from: destination,
                to: backupFile,
                allowReplace: false,
                preserveXattrs: true
            )
            return backupFile
        }

        // Phase 2: Apply merge with full rollback on any error
        do {
            for entry in plan.emptiedCompanions {
                try Task.checkCancellation()
                guard let current = POSIXFileHelpers.lstatItem(at: entry.destination),
                      POSIXFileHelpers.versionStamp(from: current) == entry.destVersion else {
                    throw FileOperationError.identityChanged(entry.destination)
                }
                let backupFile = try backupDestinationForRollback(entry.destination)
                var prepared = try await FileTransactionBridge.prepareMutation(
                    at: entry.destination,
                    expectedAfterExisted: true,
                    backupDirection: .preWriteBackup,
                    context: transactionContext
                )
                await FileTransactionBridge.markWriting(&prepared, context: transactionContext)
                _ = try POSIXFileHelpers.copyRegularFileStaged(
                    from: emptyFilePath,
                    to: entry.destination,
                    allowReplace: true,
                    preserveXattrs: false
                )
                undoLog.append(.restoreReplaced(destination: entry.destination, backupPath: backupFile))
                _ = try await FileTransactionBridge.commitMutation(&prepared, finalExisted: true, context: transactionContext)
                if let txID = prepared?.journal?.id { transactionIDs.append(txID) }
                if let verID = prepared?.backupVersionID { backupVersionIDs.append(verID) }
            }

            for entry in plan.replacements {
                try Task.checkCancellation()
                guard let current = POSIXFileHelpers.lstatItem(at: entry.destination),
                      POSIXFileHelpers.versionStamp(from: current) == entry.destVersion else {
                    throw FileOperationError.identityChanged(entry.destination)
                }
                let backupFile = try backupDestinationForRollback(entry.destination)
                var prepared = try await FileTransactionBridge.prepareMutation(
                    at: entry.destination,
                    expectedAfterExisted: true,
                    backupDirection: .preWriteBackup,
                    context: transactionContext
                )
                await FileTransactionBridge.markWriting(&prepared, context: transactionContext)
                _ = try POSIXFileHelpers.copyRegularFileStaged(
                    from: entry.source,
                    to: entry.destination,
                    allowReplace: true,
                    preserveXattrs: true
                )
                undoLog.append(.restoreReplaced(destination: entry.destination, backupPath: backupFile))
                _ = try await FileTransactionBridge.commitMutation(&prepared, finalExisted: true, context: transactionContext)
                if let txID = prepared?.journal?.id { transactionIDs.append(txID) }
                if let verID = prepared?.backupVersionID { backupVersionIDs.append(verID) }
            }

            for entry in plan.newFiles {
                try Task.checkCancellation()
                _ = try POSIXFileHelpers.copyRegularFileStaged(
                    from: entry.source,
                    to: entry.destination,
                    allowReplace: false,
                    preserveXattrs: true
                )
                if let st = POSIXFileHelpers.lstatItem(at: entry.destination) {
                    undoLog.append(.removeCreated(path: entry.destination, identity: POSIXFileHelpers.identity(from: st)))
                }
            }

            for entry in plan.newFolders {
                try Task.checkCancellation()
                try copyTreeNew(from: entry.source, to: entry.destination)
                if let st = POSIXFileHelpers.lstatItem(at: entry.destination) {
                    undoLog.append(.removeCreated(path: entry.destination, identity: POSIXFileHelpers.identity(from: st)))
                }
            }

            for entry in plan.newLinks {
                try Task.checkCancellation()
                let parent = POSIXFileHelpers.parentPath(of: entry.destination)
                let leaf = POSIXFileHelpers.lastPathComponent(of: entry.destination)
                let (dirFD, dirErr) = POSIXFileHelpers.openDirectoryNoFollow(at: parent)
                guard dirFD >= 0 else { throw POSIXFileHelpers.mapErrno(dirErr, path: parent) }
                defer { Darwin.close(dirFD) }
                let rc = entry.target.withCString { cTarget in
                    leaf.withCString { cLeaf in
                        Darwin.symlinkat(cTarget, dirFD, cLeaf)
                    }
                }
                if rc != 0 { throw POSIXFileHelpers.mapErrno(errno, path: entry.destination) }
                if let st = POSIXFileHelpers.lstatItem(at: entry.destination) {
                    undoLog.append(.removeCreated(path: entry.destination, identity: POSIXFileHelpers.identity(from: st)))
                }
            }

            for entry in plan.renames {
                try Task.checkCancellation()
                try moveEntryExclusive(
                    source: entry.source,
                    destination: entry.destination,
                    expectedIdentity: entry.identity
                )
                undoLog.append(.moveBack(currentPath: entry.destination, originalPath: entry.source, identity: entry.identity))
            }

            // Final verification before clearing source: ensure spent files weren't modified mid-merge
            for spent in plan.spentSources {
                guard let current = POSIXFileHelpers.lstatItem(at: spent.source),
                      POSIXFileHelpers.versionStamp(from: current) == spent.version else {
                    throw FileOperationError.identityChanged(spent.source)
                }
            }
        } catch {
            // Undo everything in reverse order (added/moved first, then replaced files)
            var rollbackErrors: [String] = []
            for action in undoLog.reversed() {
                switch action {
                case .moveBack(let currentPath, let originalPath, let id):
                    do {
                        try moveEntryExclusive(source: currentPath, destination: originalPath, expectedIdentity: id)
                    } catch {
                        rollbackErrors.append("moveBack \(currentPath): \(error.localizedDescription)")
                    }
                case .removeCreated(let path, let id):
                    if let st = POSIXFileHelpers.lstatItem(at: path), POSIXFileHelpers.identityMatches(id, stat: st) {
                        do {
                            try FileManager().removeItem(atPath: path)
                        } catch {
                            rollbackErrors.append("remove \(path): \(error.localizedDescription)")
                        }
                    }
                case .restoreReplaced:
                    break
                }
            }
            for action in undoLog.reversed() {
                if case .restoreReplaced(let destination, let backupPath) = action {
                    do {
                        _ = try POSIXFileHelpers.copyRegularFileStaged(
                            from: backupPath,
                            to: destination,
                            allowReplace: true,
                            preserveXattrs: true
                        )
                    } catch {
                        rollbackErrors.append("restore \(destination): \(error.localizedDescription)")
                    }
                }
            }
            if !rollbackErrors.isEmpty {
                throw FileOperationError.rollbackFailed(
                    original: error.localizedDescription,
                    rollback: rollbackErrors.joined(separator: "; ")
                )
            }
            throw error
        }

        // Phase 3: Clear spent items from source (only unchanged files and now-empty directories)
        var keptInSource = false
        if moving {
            var stoppedFamilies = Set<String>()
            for spent in plan.spentSources {
                let family = SQLiteFamilyHelper.familyKey(for: spent.source)
                if stoppedFamilies.contains(family) {
                    keptInSource = true
                    continue
                }
                if let current = POSIXFileHelpers.lstatItem(at: spent.source),
                   POSIXFileHelpers.versionStamp(from: current) == spent.version,
                   spent.source.withCString({ Darwin.unlink($0) }) == 0 {
                    continue
                }
                keptInSource = true
                stoppedFamilies.insert(family)
            }
            for folder in plan.spentFolders {
                if let current = POSIXFileHelpers.lstatItem(at: folder.source),
                   POSIXFileHelpers.identityMatches(folder.identity, stat: current),
                   folder.source.withCString({ Darwin.rmdir($0) }) == 0 {
                    continue
                }
                keptInSource = true
            }
        }

        return MergeOutcome(
            replacedCount: plan.replacements.count,
            keptInSource: keptInSource,
            transactionIDs: transactionIDs,
            backupVersionIDs: backupVersionIDs
        )
    }

    // MARK: - Batch Copy & Staged Tree Copy (`wq_copy_batch` / `wq_copy_tree_new`)

    public func copyBatch(
        items: [FileMutationItemRequest],
        toDirectory rawDestinationDirectory: String,
        conflictPolicy: FileConflictPolicy = .rename,
        transactionContext: FileTransactionContext? = nil
    ) async throws -> FileBatchMutationReport {
        let destDir = POSIXFileHelpers.canonicalVarPath(rawDestinationDirectory)
        guard POSIXFileHelpers.isValidAbsolutePathGrammar(destDir) else {
            throw FileOperationError.invalidPath(rawDestinationDirectory)
        }
        guard let destStat = POSIXFileHelpers.lstatItem(at: destDir),
              POSIXFileHelpers.isDirectory(destStat.st_mode) else {
            throw FileOperationError.itemNotFound(destDir)
        }
        if isBackupStorage(destDir) {
            throw FileOperationError.protectedPath(destDir)
        }

        let orderedIndices = SQLiteFamilyHelper.orderedIndices(for: items.map(\.sourcePath))
        var outcomesByIndex = [Int: FileBatchItemOutcome]()
        var claimed = Set<String>()
        var copiedAs = [String: String]()
        var stoppedFamilies = [String: String]()
        var replacedTotal = 0
        var transactionIDs: [UUID] = []
        var backupVersionIDs: [UUID] = []
        var firstError: FileOperationError?

        for idx in orderedIndices {
            try Task.checkCancellation()
            let request = items[idx]
            let source = POSIXFileHelpers.canonicalVarPath(request.sourcePath)
            let sourceName = POSIXFileHelpers.lastPathComponent(of: source)
            let family = SQLiteFamilyHelper.familyKey(for: source)

            do {
                let (st, statErr) = POSIXFileHelpers.lstatItemWithErrno(at: source)
                guard let st else { throw POSIXFileHelpers.mapErrno(statErr, path: source) }
                guard POSIXFileHelpers.identityMatches(request.expectedIdentity, stat: st) else {
                    throw FileOperationError.identityChanged(source)
                }
                guard POSIXFileHelpers.isRegularFile(st.st_mode) || POSIXFileHelpers.isDirectory(st.st_mode) else {
                    throw FileOperationError.unsupportedFileType(source)
                }

                if POSIXFileHelpers.isDirectory(st.st_mode) {
                    if POSIXFileHelpers.isDescendant(destDir, of: source) {
                        throw FileOperationError.protectedPath("Cannot copy directory into itself: \(source)")
                    }
                    let directDest = POSIXFileHelpers.appendingComponent(sourceName, to: destDir)
                    let exists = POSIXFileHelpers.lstatItem(at: directDest) != nil
                    if exists {
                        switch conflictPolicy {
                        case .fail:
                            throw FileOperationError.alreadyExists(directDest)
                        case .skip:
                            outcomesByIndex[idx] = FileBatchItemOutcome(sourcePath: source, destinationPath: directDest, status: .skipped)
                            continue
                        case .merge, .replace:
                            let outcome = try await mergeDirectories(
                                srcDir: source,
                                dstDir: directDest,
                                moving: false,
                                expectedIdentity: request.expectedIdentity,
                                transactionContext: transactionContext
                            )
                            replacedTotal += outcome.replacedCount
                            transactionIDs.append(contentsOf: outcome.transactionIDs)
                            backupVersionIDs.append(contentsOf: outcome.backupVersionIDs)
                            outcomesByIndex[idx] = FileBatchItemOutcome(
                                sourcePath: source,
                                destinationPath: directDest,
                                status: .merged,
                                replacedCount: outcome.replacedCount
                            )
                            continue
                        case .rename:
                            break
                        }
                    }

                    guard let targetName = SQLiteFamilyHelper.freeName(in: destDir, preferredName: sourceName, claimed: &claimed) else {
                        throw FileOperationError.alreadyExists(directDest)
                    }
                    let finalDest = POSIXFileHelpers.appendingComponent(targetName, to: destDir)
                    try copyTreeNew(from: source, to: finalDest)
                    outcomesByIndex[idx] = FileBatchItemOutcome(sourcePath: source, destinationPath: finalDest, status: .succeeded)
                } else {
                    // Regular file
                    if let failedMember = stoppedFamilies[family] {
                        throw FileOperationError.sqliteFamilyConflict("Skipped \(sourceName) because \(failedMember) failed.")
                    }
                    if let pending = SQLiteFamilyHelper.pendingRefusal(for: source) {
                        stoppedFamilies[family] = sourceName
                        throw FileOperationError.sqliteFamilyConflict(pending)
                    }

                    let targetName: String
                    if SQLiteFamilyHelper.isCompanion(sourceName) {
                        let base = SQLiteFamilyHelper.baseName(for: sourceName)
                        let suffix = SQLiteFamilyHelper.companionSuffix(for: sourceName) ?? ""
                        let dbSibling = POSIXFileHelpers.appendingComponent(base, to: POSIXFileHelpers.parentPath(of: source))
                        if let dbCopiedName = copiedAs[family] {
                            targetName = dbCopiedName + suffix
                        } else if POSIXFileHelpers.lstatItem(at: dbSibling) != nil {
                            throw FileOperationError.sqliteFamilyConflict("\(sourceName) belongs to SQLite database \(base) and can only be copied together with it.")
                        } else {
                            targetName = try resolveCopyFileName(
                                sourceName: sourceName,
                                destDir: destDir,
                                policy: conflictPolicy,
                                isSQLiteBase: false,
                                claimed: &claimed
                            )
                        }
                    } else {
                        targetName = try resolveCopyFileName(
                            sourceName: sourceName,
                            destDir: destDir,
                            policy: conflictPolicy,
                            isSQLiteBase: true,
                            claimed: &claimed
                        )
                    }

                    let finalDest = POSIXFileHelpers.appendingComponent(targetName, to: destDir)
                    let exists = POSIXFileHelpers.lstatItem(at: finalDest) != nil
                    if exists && conflictPolicy == .skip {
                        outcomesByIndex[idx] = FileBatchItemOutcome(sourcePath: source, destinationPath: finalDest, status: .skipped)
                        continue
                    }

                    var prepared: PreparedFileTransaction?
                    if exists && (conflictPolicy == .replace || conflictPolicy == .merge) {
                        prepared = try await FileTransactionBridge.prepareMutation(
                            at: finalDest,
                            expectedAfterExisted: true,
                            backupDirection: .preWriteBackup,
                            context: transactionContext
                        )
                        await FileTransactionBridge.markWriting(&prepared, context: transactionContext)
                    }

                    do {
                        _ = try POSIXFileHelpers.copyRegularFileStaged(
                            from: source,
                            to: finalDest,
                            allowReplace: exists && (conflictPolicy == .replace || conflictPolicy == .merge),
                            preserveXattrs: true
                        )
                    } catch {
                        await FileTransactionBridge.markFailed(&prepared, error: error, context: transactionContext)
                        if !SQLiteFamilyHelper.isCompanion(sourceName) {
                            stoppedFamilies[family] = sourceName
                        }
                        throw error
                    }

                    if exists && (conflictPolicy == .replace || conflictPolicy == .merge) {
                        _ = try await FileTransactionBridge.commitMutation(&prepared, finalExisted: true, context: transactionContext)
                        if let txID = prepared?.journal?.id { transactionIDs.append(txID) }
                        if let verID = prepared?.backupVersionID { backupVersionIDs.append(verID) }
                        replacedTotal += 1
                    }
                    if !SQLiteFamilyHelper.isCompanion(sourceName) {
                        copiedAs[family] = targetName
                    }
                    outcomesByIndex[idx] = FileBatchItemOutcome(
                        sourcePath: source,
                        destinationPath: finalDest,
                        status: .succeeded,
                        replacedCount: exists ? 1 : 0
                    )
                }
            } catch let opError as FileOperationError {
                outcomesByIndex[idx] = FileBatchItemOutcome(sourcePath: source, destinationPath: nil, status: .failed, error: opError)
                if firstError == nil { firstError = opError }
            } catch {
                let wrapped = FileOperationError.ioFailed(path: source, errno: errno, message: error.localizedDescription)
                outcomesByIndex[idx] = FileBatchItemOutcome(sourcePath: source, destinationPath: nil, status: .failed, error: wrapped)
                if firstError == nil { firstError = wrapped }
            }
        }

        let orderedOutcomes = (0..<items.count).compactMap { outcomesByIndex[$0] }
        let succeededCount = orderedOutcomes.filter { $0.status == .succeeded || $0.status == .merged }.count
        let skippedCount = orderedOutcomes.filter { $0.status == .skipped }.count
        let failedCount = orderedOutcomes.filter { $0.status == .failed }.count

        return FileBatchMutationReport(
            outcomes: orderedOutcomes,
            succeededCount: succeededCount,
            failedCount: failedCount,
            skippedCount: skippedCount,
            replacedCount: replacedTotal,
            keptSourceDirectories: [],
            transactionIDs: transactionIDs,
            backupVersionIDs: backupVersionIDs,
            firstError: firstError
        )
    }

    private func resolveCopyFileName(
        sourceName: String,
        destDir: String,
        policy: FileConflictPolicy,
        isSQLiteBase: Bool,
        claimed: inout Set<String>
    ) throws -> String {
        let directDest = POSIXFileHelpers.appendingComponent(sourceName, to: destDir)
        let exists = POSIXFileHelpers.lstatItem(at: directDest) != nil
        if !exists && !claimed.contains(sourceName.lowercased()) {
            claimed.insert(sourceName.lowercased())
            return sourceName
        }
        switch policy {
        case .fail:
            throw FileOperationError.alreadyExists(directDest)
        case .skip, .replace, .merge:
            return sourceName
        case .rename:
            let resolved = isSQLiteBase
                ? SQLiteFamilyHelper.freeFamilyName(in: destDir, preferredName: sourceName, claimed: &claimed)
                : SQLiteFamilyHelper.freeName(in: destDir, preferredName: sourceName, claimed: &claimed)
            guard let resolved else {
                throw FileOperationError.alreadyExists(directDest)
            }
            return resolved
        }
    }

    /// Creates a new directory `dstDir` as an all-or-nothing copy of `srcDir` via a sibling staging folder
    /// renamed with `RENAME_EXCL` (`wq_copy_tree_new`).
    private func copyTreeNew(from rawSrcDir: String, to rawDstDir: String) throws {
        let srcDir = POSIXFileHelpers.canonicalVarPath(rawSrcDir)
        let dstDir = POSIXFileHelpers.canonicalVarPath(rawDstDir)
        let dstParent = POSIXFileHelpers.parentPath(of: dstDir)
        let dstLeaf = POSIXFileHelpers.lastPathComponent(of: dstDir)

        let stageName = ".osmium-tree-\(UUID().uuidString)"
        let stageDir = POSIXFileHelpers.appendingComponent(stageName, to: dstParent)
        let fm = FileManager()
        try fm.createDirectory(atPath: stageDir, withIntermediateDirectories: false)

        var published = false
        defer {
            if !published {
                try? fm.removeItem(atPath: stageDir)
            }
        }

        func copyRecursive(src: String, dst: String, depth: Int) throws {
            try Task.checkCancellation()
            guard depth <= 128 else {
                throw FileOperationError.archiveLimitExceeded("Directory nesting exceeds limit during copy")
            }
            let names = try POSIXFileHelpers.listDirectoryNames(at: src)
            for name in names {
                try Task.checkCancellation()
                if depth == 0 && name == POSIXFileHelpers.containerMetadataPlistName { continue }
                let srcChild = POSIXFileHelpers.appendingComponent(name, to: src)
                let dstChild = POSIXFileHelpers.appendingComponent(name, to: dst)
                guard let st = POSIXFileHelpers.lstatItem(at: srcChild) else { continue }
                if POSIXFileHelpers.isDirectory(st.st_mode) {
                    try fm.createDirectory(atPath: dstChild, withIntermediateDirectories: false)
                    try copyRecursive(src: srcChild, dst: dstChild, depth: depth + 1)
                    _ = dstChild.withCString { Darwin.chmod($0, (st.st_mode & 0o777) | 0o700) }
                } else if POSIXFileHelpers.isRegularFile(st.st_mode) {
                    _ = try POSIXFileHelpers.copyRegularFileStaged(
                        from: srcChild,
                        to: dstChild,
                        allowReplace: false,
                        preserveXattrs: true
                    )
                } else if POSIXFileHelpers.isSymlink(st.st_mode),
                          let target = POSIXFileHelpers.readLinkTarget(at: srcChild) {
                    _ = target.withCString { cTarget in
                        dstChild.withCString { cDst in
                            Darwin.symlink(cTarget, cDst)
                        }
                    }
                }
            }
        }

        try copyRecursive(src: srcDir, dst: stageDir, depth: 0)
        if let srcStat = POSIXFileHelpers.lstatItem(at: srcDir) {
            _ = stageDir.withCString { Darwin.chmod($0, (srcStat.st_mode & 0o777) | 0o700) }
        }

        let (dirFD, dirErr) = POSIXFileHelpers.openDirectoryNoFollow(at: dstParent)
        guard dirFD >= 0 else { throw POSIXFileHelpers.mapErrno(dirErr, path: dstParent) }
        defer { Darwin.close(dirFD) }

        let rc = stageName.withCString { cStage in
            dstLeaf.withCString { cDst in
                Darwin.renameatx_np(dirFD, cStage, dirFD, cDst, UInt32(RENAME_EXCL))
            }
        }
        if rc != 0 {
            throw POSIXFileHelpers.mapErrno(errno, path: dstDir)
        }
        published = true
        _ = POSIXFileHelpers.syncDirectory(fd: dirFD)
    }

    // MARK: - Permissions & Immutable Lock (`wq_chmod_expecting` / `wq_set_locked_expecting`)

    public func permissionsSnapshot(at rawPath: String) throws -> FilePermissionsSnapshot {
        let path = POSIXFileHelpers.canonicalVarPath(rawPath)
        let (st, err) = POSIXFileHelpers.lstatItemWithErrno(at: path)
        guard let st else { throw POSIXFileHelpers.mapErrno(err, path: path) }
        return FilePermissionsSnapshot(
            mode: UInt16(st.st_mode & 0o7777),
            rwxMode: UInt16(st.st_mode & 0o777),
            specialBits: UInt16(st.st_mode & 0o7000),
            isImmutable: (st.st_flags & UInt32(UF_IMMUTABLE)) != 0,
            uid: st.st_uid,
            gid: st.st_gid,
            identity: POSIXFileHelpers.identity(from: st)
        )
    }

    public func setPermissions(
        at rawPath: String,
        mode: UInt16,
        expectedIdentity: FileIdentity? = nil
    ) async throws -> FilePermissionsSnapshot {
        let path = POSIXFileHelpers.canonicalVarPath(rawPath)
        let name = POSIXFileHelpers.lastPathComponent(of: path)
        guard POSIXFileHelpers.isValidAbsolutePathGrammar(path),
              !name.isEmpty,
              name != "/",
              (mode & ~UInt16(0o777)) == 0 else {
            throw FileOperationError.invalidPath(rawPath)
        }
        if isBackupStorage(path) || isProtectedPath(path) {
            throw FileOperationError.protectedPath(path)
        }

        let parentPath = POSIXFileHelpers.parentPath(of: path)
        let (parentFD, parentErr) = POSIXFileHelpers.openDirectoryNoFollow(at: parentPath)
        guard parentFD >= 0 else { throw POSIXFileHelpers.mapErrno(parentErr, path: parentPath) }
        defer { Darwin.close(parentFD) }

        let (before, beforeErr) = POSIXFileHelpers.fstatatNoFollow(dirFD: parentFD, name: name)
        guard let before else { throw POSIXFileHelpers.mapErrno(beforeErr, path: path) }
        guard POSIXFileHelpers.identityMatches(expectedIdentity, stat: before) else {
            throw FileOperationError.identityChanged(path)
        }
        guard POSIXFileHelpers.isRegularFile(before.st_mode) || POSIXFileHelpers.isDirectory(before.st_mode) else {
            throw FileOperationError.unsupportedFileType(path)
        }
        if let lockRefusal = SQLiteFamilyHelper.familyLockRefusal(for: path) {
            throw FileOperationError.sqliteFamilyConflict(lockRefusal)
        }

        // Preserve setuid, setgid, sticky bits exactly as `wq_chmod_expecting` does.
        let wanted: mode_t = (before.st_mode & 0o7000) | mode_t(mode)

        // Prefer operating through an opened verified descriptor when readable; fall back to fchmodat for mode 000.
        let openFlags: Int32 = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (POSIXFileHelpers.isDirectory(before.st_mode) ? O_DIRECTORY : 0)
        let itemFD = path.withCString { Darwin.open($0, openFlags) }
        let rc: Int32
        var changeErr: Int32 = 0
        if itemFD >= 0 {
            defer { Darwin.close(itemFD) }
            guard let opened = POSIXFileHelpers.fstatItem(fd: itemFD),
                  POSIXFileHelpers.sameObject(before, opened) else {
                throw FileOperationError.identityChanged(path)
            }
            rc = Darwin.fchmod(itemFD, wanted)
            changeErr = errno
        } else {
            rc = name.withCString { Darwin.fchmodat(parentFD, $0, wanted, AT_SYMLINK_NOFOLLOW) }
            changeErr = errno
        }

        guard rc == 0 else {
            throw POSIXFileHelpers.mapErrno(changeErr, path: path)
        }

        let (after, _) = POSIXFileHelpers.fstatatNoFollow(dirFD: parentFD, name: name)
        guard let after,
              POSIXFileHelpers.sameObject(before, after),
              (after.st_mode & 0o7777) == wanted else {
            throw FileOperationError.identityChanged(path)
        }

        return FilePermissionsSnapshot(
            mode: UInt16(after.st_mode & 0o7777),
            rwxMode: UInt16(after.st_mode & 0o777),
            specialBits: UInt16(after.st_mode & 0o7000),
            isImmutable: (after.st_flags & UInt32(UF_IMMUTABLE)) != 0,
            uid: after.st_uid,
            gid: after.st_gid,
            identity: POSIXFileHelpers.identity(from: after)
        )
    }

    public func setImmutable(
        at rawPath: String,
        locked: Bool,
        expectedIdentity: FileIdentity? = nil
    ) async throws -> FilePermissionsSnapshot {
        let path = POSIXFileHelpers.canonicalVarPath(rawPath)
        guard POSIXFileHelpers.isValidAbsolutePathGrammar(path) else {
            throw FileOperationError.invalidPath(rawPath)
        }
        if isBackupStorage(path) || isProtectedPath(path) {
            throw FileOperationError.protectedPath(path)
        }

        let (fd, openErr) = POSIXFileHelpers.openRegularNoFollow(at: path, flags: O_RDONLY)
        guard fd >= 0 else {
            if openErr == EINVAL || openErr == ELOOP {
                throw FileOperationError.unsupportedFileType(path)
            }
            throw POSIXFileHelpers.mapErrno(openErr, path: path)
        }
        defer { Darwin.close(fd) }

        guard let before = POSIXFileHelpers.fstatItem(fd: fd) else {
            throw POSIXFileHelpers.mapErrno(errno, path: path)
        }
        guard POSIXFileHelpers.identityMatches(expectedIdentity, stat: before) else {
            throw FileOperationError.identityChanged(path)
        }

        let immutableBit = UInt32(UF_IMMUTABLE)
        let wantedFlags = locked ? (before.st_flags | immutableBit) : (before.st_flags & ~immutableBit)
        if Darwin.fchflags(fd, wantedFlags) != 0 {
            throw POSIXFileHelpers.mapErrno(errno, path: path)
        }
        guard let after = POSIXFileHelpers.fstatItem(fd: fd),
              (after.st_flags & immutableBit) == (wantedFlags & immutableBit) else {
            throw FileOperationError.ioFailed(path: path, errno: ENOTSUP, message: "Immutable flag change did not persist")
        }

        return FilePermissionsSnapshot(
            mode: UInt16(after.st_mode & 0o7777),
            rwxMode: UInt16(after.st_mode & 0o777),
            specialBits: UInt16(after.st_mode & 0o7000),
            isImmutable: (after.st_flags & immutableBit) != 0,
            uid: after.st_uid,
            gid: after.st_gid,
            identity: POSIXFileHelpers.identity(from: after)
        )
    }

    // MARK: - Extended Attributes

    public func listExtendedAttributes(at rawPath: String) throws -> [String] {
        let path = POSIXFileHelpers.canonicalVarPath(rawPath)
        guard POSIXFileHelpers.lstatItem(at: path) != nil else {
            throw FileOperationError.itemNotFound(path)
        }
        return try POSIXFileHelpers.listXattrNames(at: path)
    }

    public func getExtendedAttribute(at rawPath: String, name: String) throws -> Data {
        let path = POSIXFileHelpers.canonicalVarPath(rawPath)
        guard !name.isEmpty, !name.contains("\0") else {
            throw FileOperationError.invalidPath(name)
        }
        guard POSIXFileHelpers.lstatItem(at: path) != nil else {
            throw FileOperationError.itemNotFound(path)
        }
        return try POSIXFileHelpers.getXattr(at: path, name: name)
    }

    public func setExtendedAttribute(
        at rawPath: String,
        name: String,
        value: Data,
        expectedIdentity: FileIdentity? = nil
    ) throws {
        let path = POSIXFileHelpers.canonicalVarPath(rawPath)
        guard !name.isEmpty, !name.contains("\0") else {
            throw FileOperationError.invalidPath(name)
        }
        if isBackupStorage(path) {
            throw FileOperationError.protectedPath(path)
        }
        let (st, err) = POSIXFileHelpers.lstatItemWithErrno(at: path)
        guard let st else { throw POSIXFileHelpers.mapErrno(err, path: path) }
        guard POSIXFileHelpers.identityMatches(expectedIdentity, stat: st) else {
            throw FileOperationError.identityChanged(path)
        }
        try POSIXFileHelpers.setXattr(at: path, name: name, value: value)
    }

    public func removeExtendedAttribute(
        at rawPath: String,
        name: String,
        expectedIdentity: FileIdentity? = nil
    ) throws {
        let path = POSIXFileHelpers.canonicalVarPath(rawPath)
        guard !name.isEmpty, !name.contains("\0") else {
            throw FileOperationError.invalidPath(name)
        }
        if isBackupStorage(path) {
            throw FileOperationError.protectedPath(path)
        }
        let (st, err) = POSIXFileHelpers.lstatItemWithErrno(at: path)
        guard let st else { throw POSIXFileHelpers.mapErrno(err, path: path) }
        guard POSIXFileHelpers.identityMatches(expectedIdentity, stat: st) else {
            throw FileOperationError.identityChanged(path)
        }
        try POSIXFileHelpers.removeXattr(at: path, name: name)
    }
}
