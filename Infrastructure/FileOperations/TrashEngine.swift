import Darwin
import Foundation

/// Recently Deleted / Trash & Restore engine faithful to `WQTrash.m`,
/// storing mirrored backups under `<trashRoot>/<stamp>/<original-path>` and
/// optionally composing with Osmium's BlobStore/VersionStore/JournalStore.
public final class TrashEngine: TrashEngineProtocol, Sendable {
    public let trashRootPath: String
    private let protectedRoots: Set<String>

    public init(
        trashRootPath: String,
        protectedRoots: Set<String> = [
            "/private/var/mobile/Containers",
            "/private/var/mobile/Containers/Data",
            "/private/var/mobile/Containers/Data/Application",
            "/private/var/mobile/Containers/Shared/AppGroup",
            "/private/var/containers"
        ]
    ) {
        self.trashRootPath = POSIXFileHelpers.canonicalVarPath(trashRootPath)
        self.protectedRoots = Set(protectedRoots.map { POSIXFileHelpers.canonicalVarPath($0) })
    }

    public convenience init(storagePaths: StoragePaths) {
        let trashURL = storagePaths.rootDirectory.appendingPathComponent("Trash", isDirectory: true)
        self.init(trashRootPath: trashURL.path)
    }

    // MARK: - Move to Trash

    public func moveToTrash(
        paths rawPaths: [String],
        expectedIdentities: [FileIdentity?]? = nil,
        transactionContext: FileTransactionContext? = nil
    ) async throws -> TrashMoveResult {
        guard !rawPaths.isEmpty else {
            throw FileOperationError.trashError("No paths provided to move to trash.")
        }

        let fm = FileManager()
        try fm.createDirectory(atPath: trashRootPath, withIntermediateDirectories: true)

        let stamp = BackupStamp.generate()
        let unitPath = POSIXFileHelpers.appendingComponent(stamp, to: trashRootPath)
        try fm.createDirectory(atPath: unitPath, withIntermediateDirectories: false)
        let deletedAt = BackupStamp.parseDate(stamp) ?? Date()

        var backedUpEntries: [(backupPath: String, originalPath: String, size: UInt64, versionID: UUID?)] = []
        var alsoDeletedCompanions: [String] = []
        var backupVersionIDs: [UUID] = []

        do {
            for (index, rawPath) in rawPaths.enumerated() {
                try Task.checkCancellation()
                let path = POSIXFileHelpers.canonicalVarPath(rawPath)
                guard POSIXFileHelpers.isValidAbsolutePathGrammar(path) else {
                    throw FileOperationError.invalidPath(rawPath)
                }
                if POSIXFileHelpers.isDescendant(path, of: trashRootPath) ||
                    POSIXFileHelpers.isDescendant(trashRootPath, of: path) ||
                    protectedRoots.contains(path) {
                    throw FileOperationError.protectedPath(path)
                }

                let (st, statErr) = POSIXFileHelpers.lstatItemWithErrno(at: path)
                guard let st else { throw POSIXFileHelpers.mapErrno(statErr, path: path) }

                let expectedID = expectedIdentities.flatMap { index < $0.count ? $0[index] : nil }
                guard POSIXFileHelpers.identityMatches(expectedID, stat: st) else {
                    throw FileOperationError.identityChanged(path)
                }

                if POSIXFileHelpers.isRegularFile(st.st_mode) {
                    let name = POSIXFileHelpers.lastPathComponent(of: path)
                    if let lockRefusal = SQLiteFamilyHelper.familyLockRefusal(for: path) {
                        throw FileOperationError.sqliteFamilyConflict(lockRefusal)
                    }
                    if SQLiteFamilyHelper.isCompanion(name) {
                        let base = SQLiteFamilyHelper.baseName(for: name)
                        let dbPath = POSIXFileHelpers.appendingComponent(base, to: POSIXFileHelpers.parentPath(of: path))
                        if POSIXFileHelpers.lstatItem(at: dbPath) != nil,
                           SQLiteFamilyHelper.companionHoldsChanges(at: path, size: st.st_size) {
                            throw FileOperationError.sqliteFamilyConflict(
                                "\(name) holds pending SQLite rows for \(base) and cannot be trashed alone."
                            )
                        }
                    }

                    // Move main file
                    let entry = try await backupAndUnlinkRegularFile(
                        originalPath: path,
                        unitPath: unitPath,
                        transactionContext: transactionContext
                    )
                    backedUpEntries.append(entry)
                    if let vid = entry.versionID { backupVersionIDs.append(vid) }

                    // If this is a SQLite main database, bring its companions into the same unit
                    if !SQLiteFamilyHelper.isCompanion(name) {
                        let parent = POSIXFileHelpers.parentPath(of: path)
                        for suffix in SQLiteFamilyHelper.companionSuffixes {
                            let compName = name + suffix
                            let compPath = POSIXFileHelpers.appendingComponent(compName, to: parent)
                            if let compStat = POSIXFileHelpers.lstatItem(at: compPath),
                               POSIXFileHelpers.isRegularFile(compStat.st_mode) {
                                let compEntry = try await backupAndUnlinkRegularFile(
                                    originalPath: compPath,
                                    unitPath: unitPath,
                                    transactionContext: transactionContext
                                )
                                backedUpEntries.append(compEntry)
                                alsoDeletedCompanions.append(compPath)
                                if let vid = compEntry.versionID { backupVersionIDs.append(vid) }
                            }
                        }
                    }
                } else if POSIXFileHelpers.isDirectory(st.st_mode) {
                    try await trashDirectoryRecursive(
                        dirPath: path,
                        unitPath: unitPath,
                        backedUpEntries: &backedUpEntries,
                        backupVersionIDs: &backupVersionIDs,
                        transactionContext: transactionContext
                    )
                } else {
                    // Symlink or special file: remove without backup (matches wq_delete_tree)
                    if path.withCString({ Darwin.unlink($0) }) != 0 {
                        throw POSIXFileHelpers.mapErrno(errno, path: path)
                    }
                }
            }
        } catch {
            if backedUpEntries.isEmpty {
                try? fm.removeItem(atPath: unitPath)
            }
            throw error
        }

        let unitCount = backedUpEntries.count
        let items = backedUpEntries.map { entry in
            TrashItem(
                backupPath: entry.backupPath,
                originalPath: entry.originalPath,
                unitPath: unitPath,
                unitStamp: stamp,
                unitFileCount: unitCount,
                deletedAt: deletedAt,
                size: entry.size,
                backupVersionID: entry.versionID
            )
        }

        return TrashMoveResult(
            unitPath: unitPath,
            unitStamp: stamp,
            movedItems: items,
            alsoDeletedCompanions: alsoDeletedCompanions,
            backupVersionIDs: backupVersionIDs
        )
    }

    private func trashDirectoryRecursive(
        dirPath: String,
        unitPath: String,
        backedUpEntries: inout [(backupPath: String, originalPath: String, size: UInt64, versionID: UUID?)],
        backupVersionIDs: inout [UUID],
        transactionContext: FileTransactionContext?
    ) async throws {
        let names = try POSIXFileHelpers.listDirectoryNames(at: dirPath)
        for name in names {
            try Task.checkCancellation()
            let child = POSIXFileHelpers.appendingComponent(name, to: dirPath)
            guard let st = POSIXFileHelpers.lstatItem(at: child) else { continue }
            if POSIXFileHelpers.isDirectory(st.st_mode) {
                try await trashDirectoryRecursive(
                    dirPath: child,
                    unitPath: unitPath,
                    backedUpEntries: &backedUpEntries,
                    backupVersionIDs: &backupVersionIDs,
                    transactionContext: transactionContext
                )
            } else if POSIXFileHelpers.isRegularFile(st.st_mode) {
                let entry = try await backupAndUnlinkRegularFile(
                    originalPath: child,
                    unitPath: unitPath,
                    transactionContext: transactionContext
                )
                backedUpEntries.append(entry)
                if let vid = entry.versionID { backupVersionIDs.append(vid) }
            } else {
                if child.withCString({ Darwin.unlink($0) }) != 0 {
                    throw POSIXFileHelpers.mapErrno(errno, path: child)
                }
            }
        }
        if dirPath.withCString({ Darwin.rmdir($0) }) != 0 {
            throw POSIXFileHelpers.mapErrno(errno, path: dirPath)
        }
        _ = POSIXFileHelpers.syncDirectory(at: POSIXFileHelpers.parentPath(of: dirPath))
    }

    private func backupAndUnlinkRegularFile(
        originalPath: String,
        unitPath: String,
        transactionContext: FileTransactionContext?
    ) async throws -> (backupPath: String, originalPath: String, size: UInt64, versionID: UUID?) {
        let mirrorRelative = originalPath.hasPrefix("/") ? String(originalPath.dropFirst()) : originalPath
        let backupPath = POSIXFileHelpers.appendingComponent(mirrorRelative, to: unitPath)
        let backupParent = POSIXFileHelpers.parentPath(of: backupPath)
        try FileManager().createDirectory(atPath: backupParent, withIntermediateDirectories: true)

        var prepared = try await FileTransactionBridge.prepareMutation(
            at: originalPath,
            expectedAfterExisted: false,
            backupDirection: .preWriteBackup,
            context: transactionContext
        )
        await FileTransactionBridge.markWriting(&prepared, context: transactionContext)

        let (copiedHash, copiedBytes) = try POSIXFileHelpers.copyRegularFileStaged(
            from: originalPath,
            to: backupPath,
            allowReplace: true,
            preserveXattrs: true
        )
        let (verifiedHash, verifiedBytes) = try POSIXFileHelpers.sha256OfFile(at: backupPath)
        guard copiedHash == verifiedHash && copiedBytes == verifiedBytes else {
            _ = backupPath.withCString { Darwin.unlink($0) }
            let err = FileOperationError.trashError("Backup verification failed for \(originalPath)")
            await FileTransactionBridge.markFailed(&prepared, error: err, context: transactionContext)
            throw err
        }

        if originalPath.withCString({ Darwin.unlink($0) }) != 0 {
            let err = POSIXFileHelpers.mapErrno(errno, path: originalPath)
            await FileTransactionBridge.markFailed(&prepared, error: err, context: transactionContext)
            throw err
        }
        _ = POSIXFileHelpers.syncDirectory(at: POSIXFileHelpers.parentPath(of: originalPath))

        _ = try await FileTransactionBridge.commitMutation(
            &prepared,
            finalExisted: false,
            commitDirection: .postWriteCommit,
            context: transactionContext
        )

        return (backupPath, originalPath, UInt64(max(0, copiedBytes)), prepared?.backupVersionID)
    }

    // MARK: - Recently Deleted Discovery (`wq_recently_deleted_checked`)

    public func listRecentlyDeleted() async throws -> TrashScanReport {
        let fm = FileManager()
        guard POSIXFileHelpers.lstatItem(at: trashRootPath) != nil else {
            return TrashScanReport(items: [], warning: nil)
        }

        let unitNames: [String]
        do {
            unitNames = try POSIXFileHelpers.listDirectoryNames(at: trashRootPath)
        } catch {
            throw FileOperationError.trashError("Cannot list trash root: \(error.localizedDescription)")
        }

        var incomplete = false
        var newestByOriginal: [String: TrashItem] = [:]

        for unitName in unitNames {
            if unitName.hasPrefix(".") { continue }
            guard BackupStamp.isValid(unitName), let date = BackupStamp.parseDate(unitName) else { continue }
            let unitPath = POSIXFileHelpers.appendingComponent(unitName, to: trashRootPath)
            guard let unitStat = POSIXFileHelpers.lstatItem(at: unitPath),
                  POSIXFileHelpers.isDirectory(unitStat.st_mode) else { continue }

            var regularFiles: [String] = []
            var stack = [unitPath]
            while let current = stack.popLast() {
                guard let names = try? POSIXFileHelpers.listDirectoryNames(at: current) else {
                    incomplete = true
                    continue
                }
                for name in names {
                    let child = POSIXFileHelpers.appendingComponent(name, to: current)
                    guard let st = POSIXFileHelpers.lstatItem(at: child) else {
                        incomplete = true
                        continue
                    }
                    if POSIXFileHelpers.isSymlink(st.st_mode) { continue }
                    if POSIXFileHelpers.isDirectory(st.st_mode) {
                        stack.append(child)
                    } else if POSIXFileHelpers.isRegularFile(st.st_mode) {
                        regularFiles.append(child)
                    }
                }
            }

            for filePath in regularFiles {
                guard let originalPath = originalPath(forBackupFile: filePath, unitPath: unitPath) else { continue }
                if let known = newestByOriginal[originalPath],
                   BackupStamp.compare(known.unitStamp, unitName) != .orderedAscending {
                    continue
                }
                let size = POSIXFileHelpers.lstatItem(at: filePath).map { UInt64(max(0, $0.st_size)) } ?? 0
                newestByOriginal[originalPath] = TrashItem(
                    backupPath: filePath,
                    originalPath: originalPath,
                    unitPath: unitPath,
                    unitStamp: unitName,
                    unitFileCount: regularFiles.count,
                    deletedAt: date,
                    size: size
                )
            }
        }

        var deleted: [TrashItem] = []
        for item in newestByOriginal.values {
            // Hide SQLite companions deleted together with their database in the same unit
            let name = POSIXFileHelpers.lastPathComponent(of: item.originalPath)
            if SQLiteFamilyHelper.isCompanion(name) {
                let dbPath = POSIXFileHelpers.appendingComponent(
                    SQLiteFamilyHelper.baseName(for: name),
                    to: POSIXFileHelpers.parentPath(of: item.originalPath)
                )
                if newestByOriginal[dbPath]?.unitPath == item.unitPath {
                    continue
                }
            }

            // Include only when the original path is truly missing (ENOENT / ENOTDIR)
            let (origStat, origErr) = POSIXFileHelpers.lstatItemWithErrno(at: item.originalPath)
            if origStat == nil && (origErr == ENOENT || origErr == ENOTDIR) {
                deleted.append(item)
            }
        }

        deleted.sort { a, b in
            let byStamp = BackupStamp.compare(b.unitStamp, a.unitStamp)
            if byStamp != .orderedSame {
                return byStamp == .orderedAscending
            }
            return a.originalPath < b.originalPath
        }

        let warning = incomplete ? "Some trash backup units could not be read completely." : nil
        return TrashScanReport(items: deleted, warning: warning)
    }

    private func originalPath(forBackupFile backupFile: String, unitPath: String) -> String? {
        let prefix = unitPath.hasSuffix("/") ? unitPath : unitPath + "/"
        guard backupFile.hasPrefix(prefix) else { return nil }
        let remainder = String(backupFile.dropFirst(prefix.count))
        guard !remainder.isEmpty else { return nil }
        return "/" + remainder
    }

    // MARK: - Restore (`wq_restore_deleted`)

    public func restore(
        _ item: TrashItem,
        conflictPolicy: FileConflictPolicy = .fail,
        transactionContext: FileTransactionContext? = nil
    ) async throws -> TrashRestoreResult {
        guard POSIXFileHelpers.lstatItem(at: item.backupPath) != nil else {
            throw FileOperationError.itemNotFound(item.backupPath)
        }

        let originalPath = POSIXFileHelpers.canonicalVarPath(item.originalPath)
        guard POSIXFileHelpers.isValidAbsolutePathGrammar(originalPath) else {
            throw FileOperationError.invalidPath(item.originalPath)
        }

        // Collect missing parent folders outermost-first
        var missingParents: [String] = []
        var cursor = POSIXFileHelpers.parentPath(of: originalPath)
        while cursor.count > 1 {
            if let st = POSIXFileHelpers.lstatItem(at: cursor) {
                guard POSIXFileHelpers.isDirectory(st.st_mode) else {
                    throw FileOperationError.typeMismatch(source: item.backupPath, destination: cursor)
                }
                break
            }
            missingParents.insert(cursor, at: 0)
            cursor = POSIXFileHelpers.parentPath(of: cursor)
        }

        var createdParents: [(path: String, identity: FileIdentity)] = []

        func cleanupCreatedParents() {
            for entry in createdParents.reversed() {
                guard let st = POSIXFileHelpers.lstatItem(at: entry.path),
                      POSIXFileHelpers.identityMatches(entry.identity, stat: st) else {
                    break
                }
                if entry.path.withCString({ Darwin.rmdir($0) }) != 0 {
                    break
                }
            }
        }

        do {
            for folder in missingParents {
                if folder.withCString({ Darwin.mkdir($0, 0o755) }) != 0 {
                    throw POSIXFileHelpers.mapErrno(errno, path: folder)
                }
                _ = POSIXFileHelpers.syncDirectory(at: POSIXFileHelpers.parentPath(of: folder))
                if let st = POSIXFileHelpers.lstatItem(at: folder) {
                    createdParents.append((folder, POSIXFileHelpers.identity(from: st)))
                }
            }

            let leafName = POSIXFileHelpers.lastPathComponent(of: originalPath)
            let parentDir = POSIXFileHelpers.parentPath(of: originalPath)

            // Refuse restoring a standalone SQLite companion beside an existing DB
            if SQLiteFamilyHelper.isCompanion(leafName) {
                if let refusal = SQLiteFamilyHelper.importRefusal(destinationPath: originalPath, incomingLowercasedNames: []) {
                    throw FileOperationError.sqliteFamilyConflict(refusal)
                }
            }

            // Determine destination path under conflict policy
            var targetPath = originalPath
            let targetExists = POSIXFileHelpers.lstatItem(at: originalPath) != nil
            var allowReplace = false
            if targetExists {
                switch conflictPolicy {
                case .fail, .skip:
                    throw FileOperationError.alreadyExists(originalPath)
                case .rename:
                    var claimed = Set<String>()
                    let free = SQLiteFamilyHelper.isCompanion(leafName)
                        ? SQLiteFamilyHelper.freeName(in: parentDir, preferredName: leafName, claimed: &claimed)
                        : SQLiteFamilyHelper.freeFamilyName(in: parentDir, preferredName: leafName, claimed: &claimed)
                    guard let free else { throw FileOperationError.alreadyExists(originalPath) }
                    targetPath = POSIXFileHelpers.appendingComponent(free, to: parentDir)
                case .replace, .merge:
                    allowReplace = true
                }
            }

            var prepared = try await FileTransactionBridge.prepareMutation(
                at: targetPath,
                expectedAfterExisted: true,
                backupDirection: .preRestoreBackup,
                context: transactionContext
            )
            await FileTransactionBridge.markWriting(&prepared, context: transactionContext)

            _ = try POSIXFileHelpers.copyRegularFileStaged(
                from: item.backupPath,
                to: targetPath,
                allowReplace: allowReplace,
                preserveXattrs: true
            )

            // Restore SQLite companions that were backed up in the same unit
            var restoredCompanions: [String] = []
            if !SQLiteFamilyHelper.isCompanion(leafName) {
                let targetLeaf = POSIXFileHelpers.lastPathComponent(of: targetPath)
                for suffix in SQLiteFamilyHelper.companionSuffixes {
                    let compBackup = item.backupPath + suffix
                    guard POSIXFileHelpers.lstatItem(at: compBackup) != nil else { continue }
                    let compTarget = POSIXFileHelpers.appendingComponent(targetLeaf + suffix, to: parentDir)
                    _ = try POSIXFileHelpers.copyRegularFileStaged(
                        from: compBackup,
                        to: compTarget,
                        allowReplace: true,
                        preserveXattrs: true
                    )
                    restoredCompanions.append(compTarget)
                }
            }

            let commitVersionID = try await FileTransactionBridge.commitMutation(
                &prepared,
                finalExisted: true,
                commitDirection: .restoreCommit,
                context: transactionContext
            )

            return TrashRestoreResult(
                restoredPath: targetPath,
                restoredCompanions: restoredCompanions,
                createdParentDirectories: createdParents.map(\.path),
                commitVersionID: commitVersionID
            )
        } catch {
            cleanupCreatedParents()
            throw error
        }
    }

    // MARK: - Permanent Deletion

    public func deletePermanently(unitPath rawUnitPath: String) async throws {
        let unitPath = POSIXFileHelpers.canonicalVarPath(rawUnitPath)
        guard POSIXFileHelpers.parentPath(of: unitPath) == trashRootPath,
              BackupStamp.isValid(POSIXFileHelpers.lastPathComponent(of: unitPath)) else {
            throw FileOperationError.protectedPath(unitPath)
        }
        try FileManager().removeItem(atPath: unitPath)
    }

    public func emptyTrash() async throws -> Int {
        guard POSIXFileHelpers.lstatItem(at: trashRootPath) != nil else { return 0 }
        let names = try POSIXFileHelpers.listDirectoryNames(at: trashRootPath)
        var removedUnits = 0
        let fm = FileManager()
        for name in names {
            guard BackupStamp.isValid(name) else { continue }
            let unitPath = POSIXFileHelpers.appendingComponent(name, to: trashRootPath)
            try fm.removeItem(atPath: unitPath)
            removedUnits += 1
        }
        return removedUnits
    }
}
