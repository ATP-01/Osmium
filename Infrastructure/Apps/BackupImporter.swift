import CryptoKit
import Darwin
import Foundation

/// Inspects, validates, stages, and creates app & App Group backups across:
/// - Osmium / WQ Files native typed-manifest backups
/// - Apps Manager `.adbk` ZIP archives (and unpacked folders)
/// - IconTweak v1 folders (`<yyyy-MM-dd.HH_mm_ss>` tar.gz + `.group` + `.plist`)
/// - IconTweak2 archives (`.tar` / `.zip`) and folders (`Info.plist`, `Data.tar.gz`, `Group-*.tar.gz`)
/// - Generic ZIP / directory backups containing `Documents` / `Library` or `Group`
///
/// Ported from Regitela `AppRestore.swift` and WQFiles `WQAppsSupport.h` / `WQApps.m`.
public final class BackupImporter: Sendable {
    public static let manifestFileName = "manifest.json"
    public static let wqManifestFileName = ".wqbackup.plist"
    public static let listingFileName = "listing.json"
    private static let appsManagerGroupsPrefix = "___groups___/"
    private static let excludedImportTopLevel: Set<String> = [
        AppPathSafety.containerMetadataFileName,
        AppPathSafety.containerMetadataStandInName,
        "StoreKit",
        "SystemData",
        "tmp"
    ]
    private static let excludedImportPrefixes: [String] = [
        "Library/Caches",
        "Library/SplashBoard"
    ]

    private let maxArchiveExtractBytes: UInt64

    public init(maxArchiveExtractBytes: UInt64 = ArchiveEngine.defaultMaxExtractBytes) {
        self.maxArchiveExtractBytes = maxArchiveExtractBytes
    }

    // MARK: - Inspect Backups

    /// Inspects a backup file (`.adbk`, `.zip`, `.tar`, `.tar.gz`) or directory and returns one or more descriptors.
    /// Strictly validates archive entry paths to prevent path traversal before reading or staging.
    public func inspectBackup(at url: URL) throws -> [ImportedBackupDescriptor] {
        let path = url.path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            throw AppEngineError.ioFailed("Backup source not found at \(path)")
        }

        if isDir.boolValue {
            return try inspectDirectoryBackup(at: url)
        } else {
            return try inspectArchiveBackup(at: url)
        }
    }

    // MARK: - Stage Import with Explicit Mapping & Traversal Defense

    /// Validates, extracts, maps, and hashes a backup into `stagingDirectory` without mutating any live container.
    public func stageBackup(
        descriptor: ImportedBackupDescriptor,
        into stagingDirectory: URL,
        targetInstance: AppInstance? = nil,
        cancellation: AppCancellationToken? = nil
    ) throws -> StagedBackupPayload {
        if let targetInstance,
           targetInstance.bundleID.lowercased()
               != descriptor.bundleID.lowercased() {
            throw AppEngineError.instanceIsolationViolation(
                expected: targetInstance.bundleID,
                actual: descriptor.bundleID
            )
        }
        // Stage 45: descriptor identifiers become path
        // components below (group staging roots, ADBK app
        // folder). IconTweak2 groups come from a picked
        // folder's Info.plist verbatim — a "../../x" group
        // extracted its archive outside the staging tree.
        // No identifier reaches a path join unvalidated.
        // Stage 46: an invalid group is carried in the
        // descriptor (so the plan names it dropped and the
        // restore reads partial) but never staged: every
        // group loop below skips it before any path join,
        // and the ADBK mapping closures already validate.
        // Dropping it at inspect (stage 45) verified a
        // restore that silently omitted a declared group.
        guard AppPathSafety.isValidBundleID(descriptor.bundleID)
        else {
            throw AppEngineError.invalidBundleID(
                descriptor.bundleID)
        }
        // Stage 55: a descriptor declaring several distinct
        // bundle identities (generic archive/folder markers
        // disagreeing, or a forged descriptor) has no
        // unambiguous target — inspect picked the first
        // marker in entry/source order and the restore wrote
        // into, and reread-verified inside, that guessed
        // container while `declaredBundleIDs` was never read
        // anywhere. Refuse, like every ambiguous identity.
        _ = try Self.unambiguousDeclaredBundleID(
            descriptor.declaredBundleIDs)
        guard descriptor.declaredBundleIDs.contains(where: {
            $0.lowercased() == descriptor.bundleID.lowercased()
        }) else {
            throw AppEngineError.unsupportedArchiveFormat(
                "Backup declares \(descriptor.declaredBundleIDs.joined(separator: ", ")) but names \(descriptor.bundleID) as its target; refusing to guess.")
        }

        let fm = FileManager.default
        let stagingRoot = stagingDirectory.appendingPathComponent("stage-\(UUID().uuidString)", isDirectory: true)
        let dataRoot = stagingRoot.appendingPathComponent("data", isDirectory: true)
        let groupsContainerRoot = stagingRoot.appendingPathComponent("groups", isDirectory: true)
        // Stage 43: any throw below (inspect/stage/hash/cancel)
        // must not orphan the staging tree in the shared
        // staging root; callers only clean up on success.
        var stagingSucceeded = false
        defer {
            if !stagingSucceeded {
                try? fm.removeItem(at: stagingRoot)
            }
        }
        try fm.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: groupsContainerRoot, withIntermediateDirectories: true)

        var warnings: [String] = []
        if descriptor.hasKeychain {
            warnings.append("Keychain items are not restored; you may need to sign in again.")
        }

        var skippedSymlinks = 0
        // Stage 63: excluded import trees inside a part
        // (Library/Caches, Library/SplashBoard, and the
        // excluded top-level trees inside a group) were
        // dropped by the import filter with no name on any
        // surface — tmp/StoreKit at the app root were
        // named ignored/pruned, caches inside Library
        // verified complete. Collected here, named once
        // below like pruned entries.
        var excludedNames: [String] = []
        var groupRoots: [String: URL] = [:]

        switch descriptor.format {
        case .osmiumNative:
            let srcURL = URL(fileURLWithPath: descriptor.sourcePath)
            let manifest = try loadAndValidateNativeManifest(at: srcURL, expectedBundleID: descriptor.bundleID)
            // Stage 66: specials omitted at creation are
            // named at staging too, unless inspect already
            // named them in ignoredEntries (once per
            // surface; a stale/forged descriptor must not
            // hide them).
            if let skipped = manifest.skippedSpecialFiles,
               skipped > 0,
               !descriptor.ignoredEntries.contains(
                   Self.skippedSpecialsName(skipped)) {
                warnings.append(
                    "Ignored backup entries not restored: "
                        + Self.skippedSpecialsName(skipped))
            }
            for part in manifest.parts {
                let srcPart = srcURL.appendingPathComponent(part, isDirectory: true)
                let dstPart = manifest.isGroupBackup ? dataRoot : dataRoot.appendingPathComponent(part, isDirectory: true)
                skippedSymlinks += try SafeTreeOperations
                    .copyDirectoryContents(
                        from: srcPart.path, to: dstPart.path)
            }

        case .appsManagerADBK:
            let srcURL = URL(fileURLWithPath: descriptor.sourcePath)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: srcURL.path, isDirectory: &isDir)
            if isDir.boolValue {
                let adbkRes = try stageUnpackedADBK(
                    sourceDir: srcURL,
                    bundleID: descriptor.bundleID,
                    dataRoot: dataRoot,
                    groupsContainerRoot: groupsContainerRoot,
                    groupRoots: &groupRoots
                )
                skippedSymlinks += adbkRes.skipped
                excludedNames += adbkRes.excluded
            } else {
                let adbkRes = try stageADBKArchive(
                    archiveURL: srcURL,
                    bundleID: descriptor.bundleID,
                    dataRoot: dataRoot,
                    groupsContainerRoot: groupsContainerRoot,
                    groupRoots: &groupRoots,
                    cancellation: cancellation
                )
                skippedSymlinks += adbkRes.skipped
                excludedNames += adbkRes.excluded
            }

        case .iconTweakFolder(let timestamp):
            // The timestamp is a path component too: a
            // forged descriptor naming "../../x" read an
            // archive outside the picked folder.
            guard timestamp.range(
                of: #"^\d{4}-\d{2}-\d{2}\.\d{2}_\d{2}_\d{2}$"#,
                options: .regularExpression) != nil else {
                throw AppEngineError.missingBackupParts(
                    "IconTweak timestamp \(timestamp) is invalid")
            }
            let folderURL = URL(fileURLWithPath: descriptor.sourcePath)
            let dataArchiveURL = folderURL.appendingPathComponent(timestamp)
            guard fm.fileExists(atPath: dataArchiveURL.path) else {
                throw AppEngineError.missingBackupParts("IconTweak data archive \(timestamp) not found")
            }
            let dataRes = try extractContainerArchive(
                archiveURL: dataArchiveURL,
                into: dataRoot,
                cancellation: cancellation
            )
            skippedSymlinks += dataRes.skippedSymlinks
            excludedNames += dataRes.excluded

            for groupID in descriptor.groups
            where AppPathSafety.isValidBundleID(groupID) {
                let groupArchive = folderURL.appendingPathComponent("\(timestamp)\(groupID).group")
                guard fm.fileExists(atPath: groupArchive.path) else { continue }
                let groupDir = groupsContainerRoot.appendingPathComponent(groupID, isDirectory: true)
                try fm.createDirectory(at: groupDir, withIntermediateDirectories: true)
                let gRes = try extractContainerArchive(
                    archiveURL: groupArchive,
                    into: groupDir,
                    cancellation: cancellation
                )
                skippedSymlinks += gRes.skippedSymlinks
                excludedNames += gRes.excluded
                groupRoots[groupID] = groupDir
            }

        case .iconTweak2Folder:
            let folderURL = URL(fileURLWithPath: descriptor.sourcePath)
            let dataArchiveURL = folderURL.appendingPathComponent("Data.tar.gz")
            guard fm.fileExists(atPath: dataArchiveURL.path) else {
                throw AppEngineError.missingBackupParts("IconTweak2 Data.tar.gz not found")
            }
            let dataRes = try extractContainerArchive(
                archiveURL: dataArchiveURL,
                into: dataRoot,
                cancellation: cancellation
            )
            skippedSymlinks += dataRes.skippedSymlinks
            excludedNames += dataRes.excluded

            for groupID in descriptor.groups
            where AppPathSafety.isValidBundleID(groupID) {
                let groupArchive = folderURL.appendingPathComponent("Group-\(groupID).tar.gz")
                guard fm.fileExists(atPath: groupArchive.path) else { continue }
                let groupDir = groupsContainerRoot.appendingPathComponent(groupID, isDirectory: true)
                try fm.createDirectory(at: groupDir, withIntermediateDirectories: true)
                let gRes = try extractContainerArchive(
                    archiveURL: groupArchive,
                    into: groupDir,
                    cancellation: cancellation
                )
                skippedSymlinks += gRes.skippedSymlinks
                excludedNames += gRes.excluded
                groupRoots[groupID] = groupDir
            }

        case .iconTweak2Archive:
            let archiveURL = URL(fileURLWithPath: descriptor.sourcePath)
            let innerTemp = stagingRoot.appendingPathComponent("inner-it2", isDirectory: true)
            try fm.createDirectory(at: innerTemp, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: innerTemp) }

            let outerRes = try ArchiveEngine.extractMapped(
                from: archiveURL,
                allowedRootPaths: [innerTemp.path],
                maxTotalBytes: maxArchiveExtractBytes,
                cancellation: cancellation
            ) { cleanPath in
                if cleanPath.contains("/") { return nil }
                // Stage 48: archive entry names are strings,
                // not APFS paths — case-variant Data/Group
                // archive names were silently dropped while
                // inspect still declared their groups.
                let folded = cleanPath.lowercased()
                if folded == "data.tar.gz" {
                    return innerTemp
                        .appendingPathComponent("Data.tar.gz").path
                }
                if folded.hasPrefix("group-"),
                   folded.hasSuffix(".tar.gz") {
                    let gid = String(cleanPath
                        .dropFirst("Group-".count)
                        .dropLast(".tar.gz".count))
                    guard AppPathSafety.isValidBundleID(gid)
                    else { return nil }
                    return innerTemp.appendingPathComponent(
                        "Group-\(gid).tar.gz").path
                }
                return nil
            }
            skippedSymlinks += outerRes.skippedSymlinks

            let dataArchiveURL = innerTemp.appendingPathComponent("Data.tar.gz")
            guard fm.fileExists(atPath: dataArchiveURL.path) else {
                throw AppEngineError.missingBackupParts("IconTweak2 archive missing Data.tar.gz")
            }
            let dataRes = try extractContainerArchive(
                archiveURL: dataArchiveURL,
                into: dataRoot,
                cancellation: cancellation
            )
            skippedSymlinks += dataRes.skippedSymlinks
            excludedNames += dataRes.excluded

            for groupID in descriptor.groups
            where AppPathSafety.isValidBundleID(groupID) {
                let groupArchive = innerTemp.appendingPathComponent("Group-\(groupID).tar.gz")
                guard fm.fileExists(atPath: groupArchive.path) else { continue }
                let groupDir = groupsContainerRoot.appendingPathComponent(groupID, isDirectory: true)
                try fm.createDirectory(at: groupDir, withIntermediateDirectories: true)
                let gRes = try extractContainerArchive(
                    archiveURL: groupArchive,
                    into: groupDir,
                    cancellation: cancellation
                )
                skippedSymlinks += gRes.skippedSymlinks
                excludedNames += gRes.excluded
                groupRoots[groupID] = groupDir
            }

        case .genericZip:
            let archiveURL = URL(fileURLWithPath: descriptor.sourcePath)
            let rawExtract = stagingRoot.appendingPathComponent("raw-zip", isDirectory: true)
            try fm.createDirectory(at: rawExtract, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: rawExtract) }

            let res = try ArchiveEngine.extractMapped(
                from: archiveURL,
                allowedRootPaths: [rawExtract.path],
                maxTotalBytes: maxArchiveExtractBytes,
                cancellation: cancellation
            ) { cleanPath in
                var mapped = cleanPath
                let last = (cleanPath as NSString).lastPathComponent
                // Case-folded (stage 50): a case-variant
                // metadata name is the same APFS file and
                // must take the stand-in name too.
                if last.lowercased()
                    == AppPathSafety.containerMetadataFileName
                        .lowercased() {
                    let parent = (cleanPath as NSString).deletingLastPathComponent
                    mapped = parent.isEmpty
                        ? AppPathSafety.containerMetadataStandInName
                        : parent + "/" + AppPathSafety.containerMetadataStandInName
                }
                return rawExtract.appendingPathComponent(mapped).path
            }
            skippedSymlinks += res.skippedSymlinks

            let isGroup = AppPathSafety.isGroupID(descriptor.bundleID)
            let importRoot = isGroup
                ? try findGroupImportRoot(in: rawExtract.path)
                : try findAppImportRoot(in: rawExtract.path)
            // Stage 58: a declared native/WQ manifest at
            // the import root is validated whole (parts
            // present, content hashes) before anything is
            // copied — inspect read its scope, staging must
            // prove the extracted tree still matches it.
            let declaredSkipped = try validateStagedDeclaredManifest(
                importRoot: importRoot,
                alsoCheck: rawExtract.path,
                bundleID: descriptor.bundleID)
            if declaredSkipped > 0,
               !descriptor.ignoredEntries.contains(
                   Self.skippedSpecialsName(declaredSkipped)) {
                warnings.append(
                    "Ignored backup entries not restored: "
                        + Self.skippedSpecialsName(
                            declaredSkipped))
            }
            let allowedParts = AppPathSafety.backupParts(for: descriptor.bundleID)
            for part in allowedParts {
                let srcPart = (importRoot as NSString).appendingPathComponent(part)
                guard case .success(let st) = PosixStat.lstat(path: srcPart), st.isDirectory else { continue }
                let dstPart = isGroup ? dataRoot.path : dataRoot.appendingPathComponent(part, isDirectory: true).path
                skippedSymlinks += try SafeTreeOperations
                    .copyDirectoryContents(
                        from: srcPart, to: dstPart)
            }

        case .directory:
            let isGroup = AppPathSafety.isGroupID(descriptor.bundleID)
            let importRoot = isGroup
                ? try findGroupImportRoot(in: descriptor.sourcePath)
                : try findAppImportRoot(in: descriptor.sourcePath)
            let declaredSkipped = try validateStagedDeclaredManifest(
                importRoot: importRoot,
                alsoCheck: descriptor.sourcePath,
                bundleID: descriptor.bundleID)
            if declaredSkipped > 0,
               !descriptor.ignoredEntries.contains(
                   Self.skippedSpecialsName(declaredSkipped)) {
                warnings.append(
                    "Ignored backup entries not restored: "
                        + Self.skippedSpecialsName(
                            declaredSkipped))
            }
            let allowedParts = AppPathSafety.backupParts(for: descriptor.bundleID)
            for part in allowedParts {
                let srcPart = (importRoot as NSString).appendingPathComponent(part)
                guard case .success(let st) = PosixStat.lstat(path: srcPart), st.isDirectory else { continue }
                let dstPart = isGroup ? dataRoot.path : dataRoot.appendingPathComponent(part, isDirectory: true).path
                skippedSymlinks += try SafeTreeOperations
                    .copyDirectoryContents(
                        from: srcPart, to: dstPart)
            }
        }

        // Stage 59: the staged tree is the descriptor's
        // scope, nothing wider. Generic staging copied every
        // allowed part (an extra Library outside a declared
        // Documents-only manifest), ADBK staged groups the
        // descriptor never declared, and IconTweak/ADBK
        // container archives extracted stray top-level trees
        // into the data root — the plan diff, staged receipt
        // and staged export then carried content no
        // descriptor named, while restore warnings (keyed
        // off the descriptor) never mentioned it. Prune
        // top-level data entries outside the declared parts
        // and group roots outside the declared groups before
        // hashing; a group target's data root is the group
        // container's own content and is not pruned.
        var prunedEntries: [String] = []
        if !AppPathSafety.isGroupID(descriptor.bundleID) {
            let declaredParts = Set(
                descriptor.parts.map { $0.lowercased() })
            for name in try fm.contentsOfDirectory(
                atPath: dataRoot.path)
            where !declaredParts.contains(name.lowercased()) {
                try fm.removeItem(
                    at: dataRoot.appendingPathComponent(name))
                prunedEntries.append(name)
            }
        }
        let declaredGroups = Set(
            descriptor.groups.map { $0.lowercased() })
        for (groupID, groupRoot) in groupRoots
        where !declaredGroups.contains(groupID.lowercased()) {
            try fm.removeItem(at: groupRoot)
            groupRoots[groupID] = nil
            prunedEntries.append(groupID)
        }
        // Stage 60: pruning must name what it dropped.
        // A stray tree inside an IconTweak data archive
        // (or an undeclared group) was removed here with
        // no descriptor ignored entry and no warning, so
        // the restore/export verified complete over an
        // omission nobody named. Entries the descriptor
        // already names ignored (by full name or last
        // component) are not repeated; .DS_Store is not
        // backup content on any other surface either.
        let unnamedPruned = Self.foldedUniqueSorted(
            prunedEntries.filter { name in
                name.lowercased() != ".ds_store"
                    && !descriptor.ignoredEntries
                        .contains(where: { ignored in
                            ignored.lowercased()
                                == name.lowercased()
                                || (ignored as NSString)
                                    .lastPathComponent
                                    .lowercased()
                                    == name.lowercased()
                        })
            })
        if !unnamedPruned.isEmpty {
            warnings.append(
                "Ignored backup entries not restored: "
                    + unnamedPruned.joined(
                        separator: ", "))
        }
        // Stage 63: excluded import content (above) is
        // named once, unless the descriptor already names
        // it ignored (app-root StoreKit/tmp in ADBK).
        let unnamedExcluded = Self.foldedUniqueSorted(
            excludedNames.filter { name in
                !descriptor.ignoredEntries
                    .contains(where: { ignored in
                        ignored.lowercased()
                            == name.lowercased()
                            || (ignored as NSString)
                                .lastPathComponent
                                .lowercased()
                                == name.lowercased()
                            || ignored.lowercased()
                                .hasSuffix(
                                    "/" + name.lowercased())
                    })
            })
        if !unnamedExcluded.isEmpty {
            warnings.append(
                "Excluded backup content not restored: "
                    + unnamedExcluded.joined(
                        separator: ", "))
        }

        // Compute staged parts, content hashes, and listings.
        let isGroupTarget = AppPathSafety.isGroupID(descriptor.bundleID)
        var restoredParts: [String] = []
        var partHashes: [String: String] = [:]
        var partListings: [String: [String: String]] = [:]

        if isGroupTarget {
            let sig = try TreeSignatureEngine.treeContentSignature(
                at: dataRoot.path,
                recordListing: true,
                cancellation: cancellation
            )
            if sig.exists {
                restoredParts = [AppPathSafety.groupBackupPartName]
                partHashes[AppPathSafety.groupBackupPartName] = sig.digest
                partListings[AppPathSafety.groupBackupPartName] = sig.listing
            }
        } else {
            for part in ["Documents", "Library"] {
                let partURL = dataRoot.appendingPathComponent(part, isDirectory: true)
                guard case .success(let st) = PosixStat.lstat(path: partURL.path), st.isDirectory else { continue }
                let sig = try TreeSignatureEngine.treeContentSignature(
                    at: partURL.path,
                    recordListing: true,
                    cancellation: cancellation
                )
                restoredParts.append(part)
                partHashes[part] = sig.digest
                partListings[part] = sig.listing
            }
        }

        guard !restoredParts.isEmpty else {
            try? fm.removeItem(at: stagingRoot)
            throw AppEngineError.missingBackupParts("Staged backup contains no restorable data parts.")
        }

        // Stage 48: record each staged group's listing for
        // post-restore reread verification.
        var groupListings: [String: [String: String]] = [:]
        for (groupID, groupRoot) in groupRoots {
            let sig = try TreeSignatureEngine
                .treeContentSignature(
                    at: groupRoot.path,
                    recordListing: true,
                    cancellation: cancellation
                )
            if sig.exists {
                groupListings[groupID] = sig.listing
            }
        }

        stagingSucceeded = true
        return StagedBackupPayload(
            descriptor: descriptor,
            stagingRootURL: stagingRoot,
            dataPartRootURL: dataRoot,
            restoredParts: restoredParts,
            groupStagingRoots: groupRoots,
            partHashes: partHashes,
            partListings: partListings,
            groupListings: groupListings,
            skippedSymlinks: skippedSymlinks,
            warnings: warnings
        )
    }

    // MARK: - Create Native Backup (WQApps.m)

    /// Creates a verified native Osmium backup for an isolated `AppInstance` under `backupRootURL`.
    /// Native and LiveContainer instances of the same `bundleID` are stored under separate isolated directories.
    public func createNativeBackup(
        for instance: AppInstance,
        in backupRootURL: URL,
        resolver: InstanceResolver,
        reason: String? = nil,
        note: String? = nil,
        tolerateChangingSource: Bool = false,
        versionLedger: (any AppVersionLedgerProtocol)? = nil,
        cancellation: AppCancellationToken? = nil,
        taskID: UUID = UUID()
    ) async throws -> (backupURL: URL, manifest: AppBackupManifest, versionRecord: VersionRecord?) {
        _ = try resolver.validateInstance(instance)

        let fm = FileManager.default
        let instanceBackupRoot = Self.isolatedBackupDirectory(root: backupRootURL, instance: instance)
        try fm.createDirectory(at: instanceBackupRoot, withIntermediateDirectories: true)

        let backupName = Self.makeTimestampedBackupName(in: instanceBackupRoot)
        let stagingURL = instanceBackupRoot.appendingPathComponent(".incomplete-\(UUID().uuidString)", isDirectory: true)
        let finalURL = instanceBackupRoot.appendingPathComponent(backupName, isDirectory: true)
        try fm.createDirectory(at: stagingURL, withIntermediateDirectories: true)
        // Stage 43: once the staging tree moves to its final
        // name, a later throw (version-ledger store/record)
        // must remove it too — otherwise a backup the caller
        // was told failed lists in history (and, for a safety
        // backup, orphans a "Before restore" record for a
        // restore that never started, the stage-42 shape).
        var movedToFinal = false

        do {
            let expectedParts = instance.isGroupContainer
                ? [AppPathSafety.groupBackupPartName]
                : ["Documents", "Library"]

            var copiedParts: [String] = []
            var partHashes: [String: String] = [:]
            var allListings: [String: [String: String]] = [:]
            var observedChanging = false
            var skippedSpecialFiles = 0

            for part in expectedParts {
                if cancellation?.isCancelled == true {
                    throw AppEngineError.cancelled
                }
                let srcPath = instance.isGroupContainer
                    ? instance.dataContainerPath
                    : (instance.dataContainerPath as NSString).appendingPathComponent(part)
                // Stage 40: only a proven-absent part may be
                // skipped. A part that exists but is not a
                // directory, or cannot be stat'ed (permission,
                // EMFILE), was silently dropped and the backup
                // still landed marked complete — a partial
                // backup wearing a full one's manifest.
                switch PosixStat.lstat(path: srcPath) {
                case .success(let st) where st.isDirectory:
                    break
                case .failure(let err)
                where err.posixErrno == ENOENT
                    || err.posixErrno == ENOTDIR:
                    continue
                case .success:
                    throw AppEngineError.missingBackupParts(
                        "Backup part \(part) is not a directory")
                case .failure(let err):
                    throw err
                }

                let beforeIdentity = try TreeSignatureEngine.treeMetadataSignature(at: srcPath, includeIdentity: true)
                let beforeShape = try TreeSignatureEngine.treeMetadataSignature(at: srcPath, includeIdentity: false)

                let dstPartURL = stagingURL.appendingPathComponent(part, isDirectory: true)
                // Stage 66: live specials are runtime
                // artifacts the copy cannot carry; refusing
                // would block safety backups, but discarding
                // the count under complete:true was a
                // fake-complete manifest. Record it.
                skippedSpecialFiles += try SafeTreeOperations
                    .copyDirectoryContents(
                        from: srcPath,
                        to: dstPartURL.path,
                        protectedTopLevel: instance.protectedEntryNames
                    )

                let afterIdentity = try TreeSignatureEngine.treeMetadataSignature(at: srcPath, includeIdentity: true)
                let copyShape = try TreeSignatureEngine.treeMetadataSignature(at: dstPartURL.path, includeIdentity: false)

                if beforeIdentity.digest != afterIdentity.digest || beforeShape.digest != copyShape.digest {
                    if !tolerateChangingSource {
                        throw AppEngineError.sourceKeptChanging(part)
                    }
                    observedChanging = true
                }

                if cancellation?.isCancelled == true {
                    throw AppEngineError.cancelled
                }
                let contentSig = try TreeSignatureEngine.treeContentSignature(at: dstPartURL.path, recordListing: true, cancellation: cancellation)
                copiedParts.append(part)
                partHashes[part] = contentSig.digest
                allListings[part] = contentSig.listing
            }

            // Stage 40: no copied part is no backup. Both
            // parts absent (or a group container that vanished
            // after validation) produced a complete manifest
            // over an empty directory, and every reread
            // verified it.
            guard !copiedParts.isEmpty else {
                throw AppEngineError.missingBackupParts(
                    "No backup parts could be copied for \(instance.bundleID)")
            }
            let manifest = AppBackupManifest(
                format: 1,
                complete: true,
                bundleID: instance.bundleID,
                instanceID: instance.id,
                originKind: instance.origin.isLiveContainer ? "liveContainer" : "native",
                created: Date(),
                reason: reason,
                sequence: Self.parseBackupSequence(backupName),
                name: AppPathSafety.cleanBackupName(note),
                kind: instance.isGroupContainer ? "AppGroup" : nil,
                parts: copiedParts,
                partHashes: partHashes,
                takenWhileChanging: observedChanging,
                skippedSpecialFiles: skippedSpecialFiles > 0
                    ? skippedSpecialFiles : nil
            )

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let manifestData = try encoder.encode(manifest)
            _ = try DurableFileWriter.writeAtomically(
                manifestData,
                to: stagingURL.appendingPathComponent(Self.manifestFileName)
            )
            let listingData = try encoder.encode(allListings)
            _ = try DurableFileWriter.writeAtomically(
                listingData,
                to: stagingURL.appendingPathComponent(Self.listingFileName)
            )

            try fm.moveItem(at: stagingURL, to: finalURL)
            movedToFinal = true

            var versionRecord: VersionRecord?
            if let versionLedger {
                let manifestBlob = try await versionLedger.storeBlob(manifestData)
                let entries = copiedParts.map { part in
                    VersionEntry(
                        relativePath: "\(backupName)/\(part)",
                        existed: true,
                        blobDigest: partHashes[part],
                        bytes: 0
                    )
                }
                let direction: VersionDirection = (reason == "Before restore") ? .preRestoreBackup : .preWriteBackup
                versionRecord = try await versionLedger.recordVersion(
                    asset: instance.asset,
                    relativePath: finalURL.path,
                    direction: direction,
                    taskID: taskID,
                    note: note ?? reason ?? "App backup \(backupName)",
                    entries: entries.isEmpty
                        ? [VersionEntry(relativePath: backupName, existed: true, blobDigest: manifestBlob.digest, bytes: manifestBlob.bytes)]
                        : entries,
                    pinned: reason == nil
                )
            }

            return (finalURL, manifest, versionRecord)
        } catch {
            try? fm.removeItem(at: stagingURL)
            if movedToFinal {
                try? fm.removeItem(at: finalURL)
            }
            throw error
        }
    }

    /// Stage 43: manifest reads are bounded. The catalog
    /// badge (stage 42) validates every backup child's
    /// manifest on each discovery, and history/restore read
    /// the same file — an unbounded `Data(contentsOf:)` let
    /// a planted multi-GB manifest.json stall/OOM all three.
    /// A real manifest names at most two parts and their
    /// hashes; 4 MiB is generous.
    static let maxManifestBytes = 4 * 1024 * 1024

    /// Bounded regular-file read on the descriptor (stage
    /// 44): inspect's Info/Binfo/Keychain plists were the
    /// last unbounded reads in the backup surface — a
    /// planted multi-GB plist in a picked/imported folder
    /// OOMed inspect (and the keychain file was loaded
    /// whole just to answer non-empty). Nil on missing,
    /// non-regular, unreadable, or over-cap.
    /// Full manifest validation when the generic import
    /// root carries a declared scope: manifest.json, or a
    /// .wqbackup.plist with a Parts declaration. An
    /// identity-only WQ marker declares no scope and is
    /// left to the generic rules.
    @discardableResult
    private func validateStagedDeclaredManifest(
        importRoot: String,
        alsoCheck: String? = nil,
        bundleID: String
    ) throws -> Int {
        // The manifest may sit at the extraction/source
        // root beside a wrapper import root; validate
        // every root that declares scope. A root whose
        // declared parts live under the wrapper fails
        // part existence there — that shape's hashes
        // cannot be proven against the staged tree, so
        // it refuses instead of verifying unchecked.
        // Stage 60: every root on the wrapper chain
        // from the import root up to the source root,
        // not just its ends — a declared manifest at an
        // intermediate wrapper was read by neither end
        // and staging copied parts beyond its scope.
        var skippedSpecialFiles = 0
        var roots = [importRoot]
        if let alsoCheck, alsoCheck != importRoot {
            if importRoot.hasPrefix(alsoCheck + "/") {
                var level = importRoot
                while level != alsoCheck {
                    level = (level as NSString)
                        .deletingLastPathComponent
                    roots.append(level)
                }
            } else {
                roots.append(alsoCheck)
            }
        }
        for root in roots {
            let manifestPath = (root as NSString)
                .appendingPathComponent(Self.manifestFileName)
            let wqPath = (root as NSString)
                .appendingPathComponent(Self.wqManifestFileName)
            // Stage 59: a marker present but non-regular or
            // unreadable is invalid, not absent. The
            // isRegularFile/readPlistDictionary fallthrough
            // staged generic over a manifest that had been
            // swapped for a symlink/FIFO or corrupted since
            // inspect, silently dropping its declared scope
            // (the inspect-side stage-58 rule, at staging).
            var declared = false
            if case .success(let st) =
                PosixStat.lstat(path: manifestPath) {
                guard st.isRegular else {
                    throw AppEngineError
                        .backupManifestInvalid(
                            "Backup manifest is not a regular file")
                }
                declared = true
            }
            if case .success(let st) =
                PosixStat.lstat(path: wqPath) {
                guard st.isRegular else {
                    throw AppEngineError
                        .backupManifestInvalid(
                            ".wqbackup.plist is not a regular file")
                }
                guard let dict = AppPathSafety
                        .readPlistDictionary(
                            atPath: wqPath,
                            maxBytes: Self.maxManifestBytes)
                else {
                    throw AppEngineError
                        .backupManifestInvalid(
                            "Unable to decode .wqbackup.plist")
                }
                if dict["Parts"] != nil {
                    declared = true
                }
            }
            guard declared else { continue }
            let manifest = try loadAndValidateNativeManifest(
                at: URL(fileURLWithPath: root),
                expectedBundleID: bundleID)
            skippedSpecialFiles = max(
                skippedSpecialFiles,
                manifest.skippedSpecialFiles ?? 0)
        }
        return skippedSpecialFiles
    }

    private func readBoundedData(
        atPath path: String, maxBytes: Int
    ) -> Data? {
        let fd = path.withCString {
            Darwin.open(
                $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK
                    | O_CLOEXEC)
        }
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        guard case .success(let st) = PosixStat.fstat(fd: fd),
              st.isRegular else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while data.count <= maxBytes {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(
                    fd, $0.baseAddress,
                    min($0.count, maxBytes + 1 - data.count))
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count <= maxBytes else { return nil }
        return data
    }

    private func readNativeManifest(at backupURL: URL) throws
        -> AppBackupManifest
    {
        let jsonURL = backupURL.appendingPathComponent(
            Self.manifestFileName)
        let wqPlistURL = backupURL.appendingPathComponent(
            Self.wqManifestFileName)
        var jsonManifest: AppBackupManifest?
        if FileManager.default.fileExists(atPath: jsonURL.path) {
            let fd = jsonURL.path.withCString {
                Darwin.open(
                    $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK
                        | O_CLOEXEC)
            }
            guard fd >= 0 else {
                throw AppEngineError.backupManifestInvalid(
                    "Cannot open backup manifest")
            }
            defer { Darwin.close(fd) }
            guard case .success(let st) = PosixStat.fstat(fd: fd),
                  st.isRegular else {
                throw AppEngineError.backupManifestInvalid(
                    "Backup manifest is not a regular file")
            }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while data.count <= Self.maxManifestBytes {
                let count = buffer.withUnsafeMutableBytes {
                    Darwin.read(
                        fd, $0.baseAddress,
                        min($0.count,
                            Self.maxManifestBytes + 1 - data.count))
                }
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw AppEngineError.backupManifestInvalid(
                        "Cannot read backup manifest")
                }
                data.append(contentsOf: buffer.prefix(count))
            }
            guard data.count <= Self.maxManifestBytes else {
                throw AppEngineError.backupManifestInvalid(
                    "Backup manifest exceeds size limit")
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            jsonManifest = try decoder.decode(
                AppBackupManifest.self, from: data)
        }
        if FileManager.default.fileExists(atPath: wqPlistURL.path) {
            // Stage 59: an identity-only WQ marker beside a
            // JSON manifest declares no scope to disagree
            // on (the archive dual-manifest rule); only its
            // identity must agree. Without a JSON manifest
            // it is not a native backup and parse throws.
            if let jsonManifest,
               let dict = AppPathSafety
                   .readPlistDictionary(
                       atPath: wqPlistURL.path,
                       maxBytes: Self.maxManifestBytes),
               dict["Parts"] == nil {
                guard let markerID = dict["BundleID"]
                        as? String,
                      AppPathSafety.isValidBundleID(markerID),
                      markerID.lowercased()
                        == jsonManifest.bundleID.lowercased()
                else {
                    throw AppEngineError
                        .backupManifestInvalid(
                            "Backup manifests disagree (\(jsonManifest.bundleID) vs \(dict["BundleID"] as? String ?? "?")); refusing to guess which describes this backup.")
                }
                return jsonManifest
            }
            let wqManifest = try parseWQBackupPlist(
                at: wqPlistURL)
            // Stage 55: both manifests present but naming
            // different bundles is an ambiguous identity;
            // preferring the JSON silently guessed whose
            // backup this is.
            // Stage 56: agreeing on the bundle is not
            // agreement. Parts/kind/reason/completeness/
            // hashes the JSON omits or contradicts were
            // declared by the WQ manifest and silently
            // dropped (a Library part, an exact-restore
            // purge default, a content hash) behind a
            // verified restore of the JSON's scope. Two
            // manifests are one backup only when they
            // describe the same one.
            if let jsonManifest {
                // Stage 57: nil-vs-present hashes are not
                // agreement — returning the JSON dropped the
                // WQ manifest's content-hash proof (or vice
                // versa) and the restore verified content
                // nobody had checked against either hash.
                let hashesAgree = jsonManifest.partHashes
                    == wqManifest.partHashes
                guard jsonManifest.bundleID.lowercased()
                        == wqManifest.bundleID.lowercased(),
                      Set(jsonManifest.parts)
                        == Set(wqManifest.parts),
                      jsonManifest.kind == wqManifest.kind,
                      jsonManifest.complete
                        == wqManifest.complete,
                      jsonManifest.format == wqManifest.format,
                      jsonManifest.reason == wqManifest.reason,
                      jsonManifest.takenWhileChanging
                        == wqManifest.takenWhileChanging,
                      jsonManifest.skippedSpecialFiles
                        == wqManifest.skippedSpecialFiles,
                      hashesAgree
                else {
                    throw AppEngineError.backupManifestInvalid(
                        "Backup manifests disagree (\(jsonManifest.bundleID) parts \(jsonManifest.parts) vs \(wqManifest.bundleID) parts \(wqManifest.parts)); refusing to guess which describes this backup.")
                }
                return jsonManifest
            }
            return wqManifest
        }
        if let jsonManifest { return jsonManifest }
        throw AppEngineError.backupManifestInvalid(
            "No backup manifest found in \(backupURL.lastPathComponent)")
    }

    /// Stage 58: a native/WQ manifest found inside a
    /// generic archive or nested generic folder declares
    /// the backup's scope (parts/kind/completeness/purge
    /// default), not just its identity. Only the identity
    /// was read before, so a zipped native backup missing
    /// a declared part — or carrying an extra part tree
    /// the manifest never declared — restored generic and
    /// verified complete over the difference.
    static func validateDeclaredManifestScope(
        _ manifest: AppBackupManifest,
        bundleID: String
    ) throws {
        guard manifest.complete else {
            throw AppEngineError.backupManifestInvalid(
                "Backup manifest is not marked complete")
        }
        guard manifest.format == 1 else {
            throw AppEngineError.backupManifestInvalid(
                "Unsupported backup manifest format \(manifest.format)")
        }
        guard (manifest.skippedSpecialFiles ?? 0) >= 0 else {
            throw AppEngineError.backupManifestInvalid(
                "Backup manifest skipped-special count is invalid")
        }
        let isGroup = AppPathSafety.isGroupID(bundleID)
        if isGroup && manifest.kind != "AppGroup" {
            throw AppEngineError.backupManifestInvalid(
                "Group backup missing kind=AppGroup")
        }
        if !isGroup && manifest.kind != nil {
            throw AppEngineError.backupManifestInvalid(
                "App backup has unexpected kind \(manifest.kind ?? "")")
        }
        let allowed = Set(
            AppPathSafety.backupParts(for: bundleID))
        guard !manifest.parts.isEmpty,
              Set(manifest.parts).count
                == manifest.parts.count,
              Set(manifest.parts).isSubset(of: allowed)
        else {
            throw AppEngineError.backupManifestInvalid(
                "Backup manifest contains invalid or duplicate parts")
        }
        if let hashes = manifest.partHashes {
            guard Set(hashes.keys) == Set(manifest.parts),
                  hashes.values.allSatisfy({ !$0.isEmpty })
            else {
                throw AppEngineError.backupManifestInvalid(
                    "Manifest part hashes do not match parts list")
            }
        }
    }

    /// Stage 66: descriptor name for specials omitted
    /// when the native backup was created.
    static func skippedSpecialsName(_ count: Int) -> String {
        "\(count) special file(s) omitted at backup creation"
    }

    static func foldedUniqueSorted(
        _ names: [String]
    ) -> [String] {
        var seen: [String] = []
        for name in names
        where !seen.contains(where: {
            $0.lowercased() == name.lowercased()
        }) { seen.append(name) }
        return seen.sorted()
    }

    /// Canonical part order for a declared scope.
    static func canonicalParts(
        _ parts: [String]
    ) -> [String] {
        ["Documents", "Library", "Group"].filter {
            parts.contains($0)
        }
    }

    public func loadAndValidateNativeManifest(
        at backupURL: URL,
        expectedBundleID: String,
        expectedInstanceID: String? = nil,
        verifyContentHashes: Bool = true
    ) throws -> AppBackupManifest {
        let manifest = try readNativeManifest(at: backupURL)

        guard manifest.complete else {
            throw AppEngineError.backupManifestInvalid("Backup manifest is not marked complete")
        }
        guard manifest.format == 1 else {
            throw AppEngineError.backupManifestInvalid("Unsupported backup manifest format \(manifest.format)")
        }
        guard (manifest.skippedSpecialFiles ?? 0) >= 0 else {
            throw AppEngineError.backupManifestInvalid(
                "Backup manifest skipped-special count is invalid")
        }
        // Case-folded (stage 39, as stage 38 descriptor/target):
        // a manifest recorded under a case-variant spelling is
        // the same app; the exact check silently dropped it
        // from backup history / safety re-validation. The
        // instance ID embeds the bundle spelling (and APFS
        // path), so it folds the same way.
        guard manifest.bundleID.lowercased()
            == expectedBundleID.lowercased() else {
            throw AppEngineError.instanceIsolationViolation(expected: expectedBundleID, actual: manifest.bundleID)
        }
        if let expectedInstanceID, let recordedInstance = manifest.instanceID, !recordedInstance.isEmpty {
            guard recordedInstance.lowercased()
                == expectedInstanceID.lowercased() else {
                throw AppEngineError.instanceIsolationViolation(expected: expectedInstanceID, actual: recordedInstance)
            }
        }

        let isGroup = AppPathSafety.isGroupID(expectedBundleID)
        if isGroup && manifest.kind != "AppGroup" {
            throw AppEngineError.backupManifestInvalid("Group backup missing kind=AppGroup")
        }
        if !isGroup && manifest.kind != nil {
            throw AppEngineError.backupManifestInvalid("App backup has unexpected kind \(manifest.kind ?? "")")
        }

        let allowedParts = Set(AppPathSafety.backupParts(for: expectedBundleID))
        let uniqueParts = Set(manifest.parts)
        guard !manifest.parts.isEmpty,
              uniqueParts.count == manifest.parts.count,
              uniqueParts.isSubset(of: allowedParts) else {
            throw AppEngineError.backupManifestInvalid("Backup manifest contains invalid or duplicate parts")
        }

        // Stage 43: a named part whose directory is gone is
        // not a backup, hash or no hash. The badge path
        // (verifyContentHashes: false) and hash-less WQ
        // manifests both listed such a backup while restore
        // could only fail staging it. Existence is cheap;
        // content proof stays with the hash check below.
        for part in manifest.parts {
            let partPath = backupURL.appendingPathComponent(
                part, isDirectory: true).path
            guard case .success(let st) =
                    PosixStat.lstat(path: partPath),
                  st.isDirectory else {
                throw AppEngineError.missingBackupParts(
                    "Backup part \(part) is missing")
            }
        }

        if let hashes = manifest.partHashes {
            guard Set(hashes.keys) == uniqueParts else {
                throw AppEngineError.backupManifestInvalid("Manifest part hashes do not match parts list")
            }
            for (part, expectedHash) in hashes {
                guard !expectedHash.isEmpty else {
                    throw AppEngineError.backupManifestInvalid("Empty hash for part \(part)")
                }
                // Stage 42: the catalog badge validates the
                // manifest itself without re-hashing every
                // part on each discovery (a multi-GB backup
                // would stall catalog/intent resolution);
                // history/restore keep the full hash proof.
                guard verifyContentHashes else { continue }
                let partURL = backupURL.appendingPathComponent(part, isDirectory: true)
                let sig = try TreeSignatureEngine.treeContentSignature(at: partURL.path, recordListing: false)
                guard sig.exists, sig.digest == expectedHash else {
                    throw AppEngineError.backupContentHashMismatch(part: part)
                }
            }
        }

        return manifest
    }

    public static func isolatedBackupDirectory(root: URL, instance: AppInstance) -> URL {
        let digest = SHA256.hash(data: Data(instance.id.utf8))
        let shortHash = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        let originPrefix = instance.origin.isLiveContainer ? "lc" : "native"
        // Stage 48: the bundle ID reaches a path component
        // here; a forged record's "../" spelling escaped the
        // backup root. Discovery IDs are already valid, so
        // sanitize only changes forged shapes.
        let safeBundle = instance.bundleID.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0)
                || $0 == "." || $0 == "-" || $0 == "_"
                ? Character($0) : "-"
        }
        return root
            .appendingPathComponent(
                "\(originPrefix)-\(String(safeBundle))-\(shortHash)",
                isDirectory: true)
    }

    // MARK: - Format Inspection Helpers

    private func inspectDirectoryBackup(at url: URL) throws -> [ImportedBackupDescriptor] {
        let fm = FileManager.default
        let path = url.path

        // Stage 56: format detection below is first-match,
        // so a folder carrying two formats' markers
        // (native manifest + Info.plist, Info.plist +
        // Binfo.plist, either + IconTweak timestamps)
        // restored the first format and verified while
        // the other format's declared identity/groups/
        // parts were silently omitted — the stage-55
        // disagreeing-marker shape across formats. A
        // marker declaring an invalid identity likewise
        // fell through to a later format instead of
        // refusing. One folder, one format, and every
        // top-level declared identity must agree with it.
        var formatMarkers: [(String, String)] = []
        // Stage 59: an identity-only .wqbackup.plist (no
        // Parts declaration) declares no scope and is not
        // a native format marker — the archive inspector
        // already treats it as a generic identity, but the
        // folder inspector fed it to readNativeManifest,
        // which threw on the missing scope fields, so the
        // same backup inspected from a zip and refused
        // from its extracted folder. A present-but-invalid
        // marker (non-regular, unreadable, no valid
        // BundleID) still refuses, never falls through.
        var hasNativeManifest = false
        if case .success(_) = PosixStat.lstat(
            path: url.appendingPathComponent(
                Self.manifestFileName).path) {
            hasNativeManifest = true
        } else if case .success(let wqStat) =
            PosixStat.lstat(
                path: url.appendingPathComponent(
                    Self.wqManifestFileName).path) {
            guard wqStat.isRegular,
                  let dict = AppPathSafety
                      .readPlistDictionary(
                          atPath: url.appendingPathComponent(
                              Self.wqManifestFileName).path,
                          maxBytes: Self.maxManifestBytes),
                  let markerID = dict["BundleID"] as? String,
                  AppPathSafety.isValidBundleID(markerID)
            else {
                throw AppEngineError.backupManifestInvalid(
                    ".wqbackup.plist declares no valid bundle identifier")
            }
            hasNativeManifest = dict["Parts"] != nil
        }
        if hasNativeManifest {
            let manifest = try readNativeManifest(at: url)
            formatMarkers.append(("native", manifest.bundleID))
        }
        for (fileName, formatName) in [
            ("Info.plist", "IconTweak2"),
            ("Binfo.plist", "AppsManager"),
        ] {
            let markerPath = url.appendingPathComponent(
                fileName).path
            // Stage 57: a marker file that is present but
            // unreadable, not a dictionary, or missing its
            // id is an invalid marker, not no marker —
            // falling through restored a later format (or
            // the generic folder-name guess) while this
            // format's declared scope was omitted.
            guard case .success(_) = PosixStat.lstat(
                path: markerPath) else { continue }
            guard let dict = AppPathSafety
                    .readPlistDictionary(
                        atPath: markerPath,
                        maxBytes: Self.maxManifestBytes),
                  let rawID = dict["id"] else {
                throw AppEngineError.backupManifestInvalid(
                    "\(fileName) declares no bundle identifier")
            }
            guard let markerID = rawID as? String,
                  AppPathSafety.isValidBundleID(markerID)
            else {
                throw AppEngineError.backupManifestInvalid(
                    "\(fileName) declares an invalid bundle identifier")
            }
            formatMarkers.append((formatName, markerID))
        }
        let topChildren = (try? fm.contentsOfDirectory(
            atPath: path)) ?? []
        if topChildren.contains(where: {
            $0.range(
                of: #"^\d{4}-\d{2}-\d{2}\.\d{2}_\d{2}_\d{2}$"#,
                options: .regularExpression) != nil
        }) {
            formatMarkers.append(
                ("IconTweak", url.lastPathComponent))
        }
        guard formatMarkers.count <= 1 else {
            throw AppEngineError.unsupportedArchiveFormat(
                "Backup folder contains multiple backup formats (\(formatMarkers.map { "\($0.0): \($0.1)" }.joined(separator: ", "))); refusing to guess which one it is.")
        }
        _ = try Self.unambiguousDeclaredBundleID(
            formatMarkers.map(\.1)
                + (try readDeclaredBundles(in: path)))

        // 1. Osmium/WQ Native backup
        if hasNativeManifest {
            let manifest = try readNativeManifest(at: url)
            // Stage 59: inspect validates the declared
            // scope whole, like the generic branches — an
            // incomplete manifest, invalid/duplicate parts,
            // a kind mismatch, or a declared part with no
            // directory produced a descriptor (parts and
            // exact-restore default included) that only
            // failed at staging, after the user reviewed a
            // plan built on it. Content hashes stay with
            // staging/history.
            guard AppPathSafety.isValidBundleID(
                manifest.bundleID) else {
                throw AppEngineError.invalidBundleID(
                    manifest.bundleID)
            }
            try Self.validateDeclaredManifestScope(
                manifest, bundleID: manifest.bundleID)
            for part in manifest.parts
            where !isDirectory(
                (path as NSString)
                    .appendingPathComponent(part)) {
                throw AppEngineError.missingBackupParts(
                    "Backup part \(part) is missing")
            }
            return [ImportedBackupDescriptor(
                format: .osmiumNative,
                sourcePath: path,
                bundleID: manifest.bundleID,
                declaredBundleIDs: [manifest.bundleID],
                displayName: manifest.name ?? manifest.bundleID,
                createdAt: manifest.created,
                parts: manifest.parts,
                // Stage 58: entries outside the declared
                // scope (a Library tree the manifest never
                // declared, stray files) were dropped with
                // ignoredEntries empty, verifying complete
                // over them — the generic branches name
                // theirs, and the warning makes it partial.
                ignoredEntries: detectGenericIgnoredEntries(
                    in: path,
                    keptParts: Set(manifest.parts))
                    + ((manifest.skippedSpecialFiles ?? 0) > 0
                        ? [Self.skippedSpecialsName(
                            manifest.skippedSpecialFiles ?? 0)]
                        : []),
                defaultMergeSemantics: manifest.purgesMissingPartsByDefault ? .exactRestore : .preserveExtra
            )]
        }

        // 2. IconTweak2 Folder (Info.plist)
        let infoPlistPath = url.appendingPathComponent("Info.plist").path
        if let info = AppPathSafety.readPlistDictionary(
                atPath: infoPlistPath,
                maxBytes: Self.maxManifestBytes),
           let descriptor = buildIconTweak2Descriptor(
                info: info,
                format: .iconTweak2Folder,
                sourcePath: path,
                keychainData: folderKeychainData(
                    atPath: url.appendingPathComponent(
                        "Keychain.plist").path),
                keychainPresent: topChildren.contains {
                    $0.lowercased() == "keychain.plist"
                },
                ignoredEntries: Self
                    .iconTweak2IgnoredEntries(
                        names: topChildren,
                        declaredGroups: info["groups"]
                            as? [String] ?? [])
           ) {
            return [descriptor]
        }

        // 3. Unpacked Apps Manager (.adbk folder with Binfo.plist)
        let binfoPath = url.appendingPathComponent("Binfo.plist").path
        if let binfo = AppPathSafety.readPlistDictionary(
                atPath: binfoPath,
                maxBytes: Self.maxManifestBytes),
           let bundleID = binfo["id"] as? String,
           AppPathSafety.isValidBundleID(bundleID) {
            let groupsDir = url.appendingPathComponent("___groups___")
            // Stage 45: an existing but unreadable groups
            // folder is not "no groups" — the descriptor
            // then planned a restore without them and
            // verified it as complete.
            let groupEntries: [String]
            if fm.fileExists(atPath: groupsDir.path) {
                groupEntries = try fm.contentsOfDirectory(
                    atPath: groupsDir.path)
            } else {
                groupEntries = []
            }
            var groups: [String] = []
            var prefMappings: [String: String] = [:]
            let hasTopLevelPref = fm.fileExists(
                atPath: url.appendingPathComponent(
                    "\(bundleID).plist").path)
            if hasTopLevelPref {
                prefMappings["\(bundleID).plist"] = "Library/Preferences/\(bundleID).plist"
            }
            for item in groupEntries.sorted() where !item.hasPrefix(".") {
                // Case-folded suffix (stage 50, as the
                // archive inspector stage 48): a ".PLIST"
                // group pref was omitted from the descriptor
                // and the restore verified without it.
                if item.lowercased().hasSuffix(".plist") {
                    let gid = String(item.dropLast(".plist".count))
                    prefMappings["___groups___/\(item)"] = "groups/\(gid)/Library/Preferences/\(gid).plist"
                    // Stage 45: a pref-only group is a group
                    // (the archive inspector already lists
                    // it); omitting it staged its prefs
                    // under groups/ but planned no group
                    // restore, verified as fully restored.
                    // Stage 46: an invalid gid is carried
                    // too (never staged), so the plan names
                    // it dropped instead of verifying
                    // without it.
                    if !gid.isEmpty,
                       !groups.contains(where: {
                           $0.lowercased() == gid.lowercased()
                       }) {
                        groups.append(gid)
                    }
                } else {
                    var isSubDir: ObjCBool = false
                    if fm.fileExists(atPath: groupsDir.appendingPathComponent(item).path, isDirectory: &isSubDir),
                       isSubDir.boolValue,
                       !groups.contains(where: {
                           $0.lowercased() == item.lowercased()
                       }) {
                        groups.append(item)
                    }
                }
            }
            return [ImportedBackupDescriptor(
                format: .appsManagerADBK,
                sourcePath: path,
                bundleID: bundleID,
                declaredBundleIDs: [bundleID],
                displayName: (binfo["displayName"] as? String) ?? bundleID,
                createdAt: binfo["date"] as? Date,
                groups: groups,
                // Stage 63: an empty __private_info (zero
                // bytes / empty collection / empty tree)
                // omits nothing; presence alone made every
                // such backup read partial (the stage-62
                // empty-keychain shape, ADBK spelling).
                hasKeychain: omittedContentPresent(
                    atPath: url.appendingPathComponent(
                        "__private_info").path),
                // Stage 46: the top-level pref stages into
                // Library/Preferences, so Library is a
                // restorable part even when the app folder
                // has no Library (the archive inspector
                // already counted it). Without this a
                // pref-only backup planned no parts at all,
                // and a Documents+pref backup restored
                // Documents only, verified, pref dropped.
                parts: {
                    var detected = detectAvailableParts(
                        in: url.appendingPathComponent(
                            bundleID).path)
                    if hasTopLevelPref,
                       !detected.contains("Library") {
                        detected.append("Library")
                    }
                    return detected
                }(),
                topLevelPreferenceMappings: prefMappings,
                ignoredEntries: detectADBKIgnoredEntries(in: url.path, bundleID: bundleID),
                defaultMergeSemantics: .preserveExtra
            )]
        }

        // 4. IconTweak v1 folder (yyyy-MM-dd.HH_mm_ss archives)
        let children = (try? fm.contentsOfDirectory(atPath: path)) ?? []
        let datePattern = #"^\d{4}-\d{2}-\d{2}\.\d{2}_\d{2}_\d{2}$"#
        let timestamps = children.filter { $0.range(of: datePattern, options: .regularExpression) != nil }.sorted(by: >)
        if !timestamps.isEmpty {
            let bundleID = url.lastPathComponent
            guard AppPathSafety.isValidBundleID(bundleID) else {
                throw AppEngineError.invalidBundleID(bundleID)
            }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd.HH_mm_ss"
            // Stage 58: children no timestamp descriptor
            // restores are named ignored, not omitted
            // behind a verified restore.
            let v1Ignored = Self.foldedUniqueSorted(
                children.filter { name in
                    let folded = name.lowercased()
                    if folded == ".ds_store" { return false }
                    return !timestamps.contains { stamp in
                        name == stamp
                            || folded == "\(stamp).plist"
                            || (name.hasPrefix(stamp)
                                && folded.hasSuffix(".group"))
                    }
                })
            return timestamps.map { stamp in
                let groups = children
                    .filter { $0.hasPrefix(stamp) && $0.lowercased().hasSuffix(".group") }
                    .map { String($0.dropFirst(stamp.count).dropLast(".group".count)) }
                    .filter { !$0.isEmpty }
                    .sorted()
                let keychainData = folderKeychainData(
                    atPath: url.appendingPathComponent(
                        "\(stamp).plist").path)
                return ImportedBackupDescriptor(
                    format: .iconTweakFolder(timestamp: stamp),
                    sourcePath: path,
                    bundleID: bundleID,
                    declaredBundleIDs: [bundleID],
                    displayName: LaunchServicesStoreParser.builtinSystemNames[bundleID] ?? bundleID,
                    createdAt: formatter.date(from: stamp),
                    groups: groups,
                    hasKeychain: keychainOmitted(
                        declared: false,
                        present: children.contains {
                            $0.lowercased()
                                == "\(stamp).plist"
                        },
                        data: keychainData),
                    parts: ["Documents", "Library"],
                    ignoredEntries: v1Ignored,
                    defaultMergeSemantics: .preserveExtra
                )
            }
        }

        // 5. Generic directory backup containing Documents/Library
        // Stage 59: a generic App Group folder (Group tree
        // + identity marker, the extracted form of the
        // generic zip the archive inspector accepts) has
        // no Documents/Library root, so findAppImportRoot
        // refused it outright. Fall back to the group
        // root only when no app root exists; ambiguity
        // still refuses.
        let importRoot: String
        var usedGroupFallback = false
        do {
            importRoot = try findAppImportRoot(in: path)
        } catch AppEngineError.missingBackupParts {
            importRoot = try findGroupImportRoot(in: path)
            usedGroupFallback = true
        }
        // Stage 56: identity markers at the picked root
        // declare the backup too, even when the import
        // root nested below them; reading only the import
        // root let the folder-name fallback guess a
        // target the source-root marker contradicted
        // (the archive inspector reads markers at any
        // depth).
        // Stage 60: markers on every wrapper-chain root
        // declare the backup, not just the ends — an
        // identity/scope manifest at an intermediate
        // wrapper was read by neither end, so its
        // declared scope was restored beyond, verified.
        let chainRoots = Self.chainRoots(
            from: importRoot, upTo: path)
        var declared: [String] = []
        for root in chainRoots {
            for id in try readDeclaredBundles(in: root)
            where !declared.contains(where: {
                $0.lowercased() == id.lowercased()
            }) {
                declared.append(id)
            }
        }
        // Stage 55: disagreeing identity markers are an
        // ambiguous target, never first-in-source-order.
        let bundleID = try Self.unambiguousDeclaredBundleID(
            declared) ?? url.lastPathComponent
        guard AppPathSafety.isValidBundleID(bundleID) else {
            throw AppEngineError.invalidBundleID(bundleID)
        }
        // A group identity over app parts (or an app
        // identity over a group-only root) has no staging
        // shape: staging looks for the other root and
        // fails after a plan was reviewed. Refuse here.
        if AppPathSafety.isGroupID(bundleID) {
            // The marker may sit at a wrapper ancestor
            // (stage 60, as staging's group finder).
            let groupShape = isDirectory(
                (importRoot as NSString)
                    .appendingPathComponent(
                        AppPathSafety.groupBackupPartName))
                && chainRoots.contains(where: { root in
                    isRegularFile(
                        (root as NSString)
                            .appendingPathComponent(
                                Self.wqManifestFileName))
                        || isRegularFile(
                            (root as NSString)
                                .appendingPathComponent(
                                    Self.manifestFileName))
                })
            guard groupShape else {
                throw AppEngineError.missingBackupParts(
                    "App Group backup part Group is missing")
            }
        } else if usedGroupFallback {
            throw AppEngineError.missingBackupParts(
                "No Documents or Library folder found inside backup.")
        }
        // Stage 58: a native/WQ manifest at the nested
        // import root declares scope, not just identity
        // (the archive rule). Declared parts replace
        // detected ones; a declared part with no
        // directory is missing, not undeclared; the
        // purge default follows the manifest.
        var descriptorParts = AppPathSafety.isGroupID(bundleID)
            ? [AppPathSafety.groupBackupPartName]
            : detectAvailableParts(in: importRoot)
        var mergeSemantics = BackupMergeSemantics.preserveExtra
        var chainScopes: [AppBackupManifest] = []
        for root in chainRoots {
            if let found = try declaredScopeManifest(
                in: root) {
                chainScopes.append(found)
            }
        }
        if let firstScope = chainScopes.first,
           chainScopes.contains(where: { other in
               other.bundleID.lowercased()
                   != firstScope.bundleID.lowercased()
                   || Set(other.parts)
                       != Set(firstScope.parts)
                   || other.kind != firstScope.kind
                   || other.complete != firstScope.complete
                   || other.format != firstScope.format
                   || other.reason != firstScope.reason
                   || other.takenWhileChanging
                       != firstScope.takenWhileChanging
                   || other.skippedSpecialFiles
                       != firstScope.skippedSpecialFiles
                   || other.partHashes
                       != firstScope.partHashes
           }) {
            throw AppEngineError.backupManifestInvalid(
                "Backup manifests disagree; refusing to guess which describes this backup.")
        }
        if let scope = chainScopes.first {
            guard scope.bundleID.lowercased()
                    == bundleID.lowercased() else {
                throw AppEngineError
                    .unsupportedArchiveFormat(
                        "Backup declares \(scope.bundleID) but names \(bundleID) as its target; refusing to guess.")
            }
            try Self.validateDeclaredManifestScope(
                scope, bundleID: bundleID)
            for part in scope.parts
            where !isDirectory(
                (importRoot as NSString)
                    .appendingPathComponent(part)) {
                throw AppEngineError.missingBackupParts(
                    "Backup part \(part) is missing")
            }
            descriptorParts = Self.canonicalParts(
                scope.parts)
            mergeSemantics = scope
                .purgesMissingPartsByDefault
                ? .exactRestore : .preserveExtra
        }
        // Stage 58: entries beside the wrapper chain to
        // a nested import root are outside the restore
        // too; only the import root's own strays were
        // named, so a sibling tree verified complete.
        var ignored = detectGenericIgnoredEntries(
            in: importRoot,
            keptParts: Set(descriptorParts))
        if let scope = chainScopes.first,
           (scope.skippedSpecialFiles ?? 0) > 0 {
            ignored.append(Self.skippedSpecialsName(
                scope.skippedSpecialFiles ?? 0))
        }
        ignored.append(contentsOf:
            siblingIgnoredEntries(
                sourceRoot: path, importRoot: importRoot))
        return [ImportedBackupDescriptor(
            format: .directory,
            sourcePath: path,
            bundleID: bundleID,
            declaredBundleIDs: declared.isEmpty ? [bundleID] : declared,
            displayName: LaunchServicesStoreParser.builtinSystemNames[bundleID] ?? bundleID,
            parts: descriptorParts,
            ignoredEntries: Array(Set(ignored)).sorted(),
            defaultMergeSemantics: mergeSemantics
        )]
    }

    private func inspectArchiveBackup(at url: URL) throws -> [ImportedBackupDescriptor] {
        let entries = try ArchiveEngine.readEntries(from: url, maxTotalBytes: maxArchiveExtractBytes)

        // Validate EVERY entry path & link target upfront (strict traversal defense!).
        var cleanEntries: [(entry: ArchiveEntry, cleanPath: String)] = []
        cleanEntries.reserveCapacity(entries.count)
        for entry in entries {
            guard let clean = try ArchivePathValidator.sanitizeRelativePath(entry.rawName) else {
                continue
            }
            // Case-folded (stage 50): stage 49 folded the
            // extract skip, but inspect still declared
            // parts/bundle IDs from a "__macosx/" tree the
            // stage then dropped.
            if clean.lowercased() == "__macosx"
                || clean.lowercased()
                    .hasPrefix("__macosx/") { continue }
            switch entry.kind {
            case .symlink(let target), .hardlink(let target):
                try ArchivePathValidator.validateLinkTarget(entryRelativePath: clean, linkTarget: target)
            default:
                break
            }
            cleanEntries.append((entry, clean))
        }

        let byPath: [String: ArchiveEntry] = Dictionary(
            cleanEntries.map { ($0.cleanPath, $0.entry) },
            uniquingKeysWith: { first, _ in first }
        )
        // Stage 48: format marker files match case-folded —
        // a "binfo.plist" archive fell through to generic
        // handling and its declared groups/prefs vanished.
        let byFoldedPath: [String: ArchiveEntry] = Dictionary(
            cleanEntries.map {
                ($0.cleanPath.lowercased(), $0.entry)
            },
            uniquingKeysWith: { first, _ in first }
        )

        // Stage 55: duplicate format-marker entries with
        // different contents are an ambiguous identity —
        // inspect read the first Binfo/Info while staging
        // extraction overwrote with the last. Identical
        // duplicates are harmless.
        for marker in ["info.plist", "binfo.plist"] {
            let markerData = cleanEntries
                .filter { $0.cleanPath.lowercased() == marker }
                .map { $0.entry.data }
            if Set(markerData.compactMap { $0 }).count > 1
                || (markerData.count > 1
                    && markerData.contains(nil)) {
                throw AppEngineError.unsupportedArchiveFormat(
                    "Archive contains multiple differing \(marker) entries; refusing to guess which backup it declares.")
            }
        }

        // Stage 56: the folder rule for archives. Format
        // detection is first-match, so Info.plist +
        // Binfo.plist restored IconTweak2 and verified
        // while the AppsManager identity/groups/prefs
        // were omitted, an invalid Info identity fell
        // through to a later format, and a generic
        // declared marker (.wqbackup/metadata anywhere
        // in the tree) naming another bundle was ignored
        // by both format branches. One archive, one
        // format, every declared identity agreeing.
        var formatMarkers: [(String, String)] = []
        var declaredIdentities: [String] = []
        for (fileName, formatName) in [
            ("info.plist", "IconTweak2"),
            ("binfo.plist", "AppsManager"),
        ] {
            guard let entry = byFoldedPath[fileName]
            else { continue }
            // Stage 57: a present marker with no readable
            // id is invalid, not absent — falling through
            // restored a later format/generic guess while
            // this format's scope was omitted.
            guard let data = entry.data,
                  let dict = (try? PropertyListSerialization
                      .propertyList(from: data, format: nil))
                      as? [String: Any],
                  let rawID = dict["id"] else {
                throw AppEngineError.backupManifestInvalid(
                    "\(fileName) declares no bundle identifier")
            }
            guard let markerID = rawID as? String,
                  AppPathSafety.isValidBundleID(markerID)
            else {
                throw AppEngineError.backupManifestInvalid(
                    "\(fileName) declares an invalid bundle identifier")
            }
            formatMarkers.append((formatName, markerID))
            declaredIdentities.append(markerID)
        }
        // Stage 57: a native manifest at a backup root
        // (top level, or beside Documents/Library/Group)
        // is a format marker in an archive too. Only
        // Info/Binfo counted before, so Info.plist +
        // .wqbackup.plist/manifest.json restored
        // IconTweak2 verified while the native parts/
        // kind/purge scope was omitted, and a zipped
        // native backup's manifest.json identity was
        // invisible to the generic filename fallback.
        // A manifest buried in app data (no part beside
        // it) declares nothing.
        let foldedPaths = cleanEntries.map {
            $0.cleanPath.lowercased()
        }
        func isBackupRootMarker(_ clean: String) -> Bool {
            let parent = (clean as NSString)
                .deletingLastPathComponent
            if parent.isEmpty { return true }
            let prefix = parent.lowercased() + "/"
            return ["documents", "library", "group"]
                .contains { part in
                    foldedPaths.contains {
                        $0 == prefix + part
                            || $0.hasPrefix(
                                prefix + part + "/")
                    }
                }
        }
        var nativeMarkerIDs: [String] = []
        var nativeManifestData: [Data?] = []
        // Stage 58: declared scope of root native/WQ
        // manifests (see validateDeclaredManifestScope).
        var nativeJSONScope: AppBackupManifest?
        var nativeWQScope: AppBackupManifest?
        var nativeWQData: [Data?] = []
        for (entry, clean) in cleanEntries {
            // Group-container metadata under the AppsManager
            // groups tree declares a group, not the app.
            if clean.lowercased().hasPrefix(
                Self.appsManagerGroupsPrefix) { continue }
            let last = (clean as NSString).lastPathComponent
            let rootMarker = isBackupRootMarker(clean)
            if last.lowercased()
                == Self.manifestFileName.lowercased(),
               rootMarker {
                nativeManifestData.append(entry.data)
                guard let data = entry.data,
                      let dict = (try? JSONSerialization
                          .jsonObject(with: data))
                          as? [String: Any],
                      let bid = dict["bundleID"] as? String,
                      AppPathSafety.isValidBundleID(bid)
                else {
                    throw AppEngineError
                        .backupManifestInvalid(
                            "manifest.json declares no valid bundle identifier")
                }
                nativeMarkerIDs.append(bid)
                if !declaredIdentities.contains(where: {
                    $0.lowercased() == bid.lowercased()
                }) { declaredIdentities.append(bid) }
                // A root manifest.json is the native typed
                // manifest: undecodable scope fields are an
                // invalid marker, not a generic identity.
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                guard let scope = try? decoder.decode(
                    AppBackupManifest.self, from: data)
                else {
                    throw AppEngineError
                        .backupManifestInvalid(
                            "manifest.json is not a valid native backup manifest")
                }
                nativeJSONScope = scope
                continue
            }
            let key: String?
            if last.lowercased()
                == Self.wqManifestFileName.lowercased() {
                key = "BundleID"
            } else if last.lowercased()
                == AppPathSafety.containerMetadataFileName
                    .lowercased()
                || last.lowercased()
                    == AppPathSafety
                        .containerMetadataStandInName
                        .lowercased() {
                key = "MCMMetadataIdentifier"
            } else {
                key = nil
            }
            guard let key else { continue }
            // Each entry's own data (stage 56): duplicate
            // marker entries resolved through byPath read
            // the first entry's identity for every copy,
            // hiding a differing second declaration.
            guard let data = entry.data,
                  let dict = (try? PropertyListSerialization
                      .propertyList(from: data, format: nil))
                      as? [String: Any],
                  let bid = dict[key] as? String
            else {
                // A root marker declaring nothing readable
                // is invalid (stage 57); a same-named file
                // buried in app data is not a marker.
                if rootMarker {
                    throw AppEngineError
                        .backupManifestInvalid(
                            "\(last) declares no bundle identifier")
                }
                continue
            }
            guard AppPathSafety.isValidBundleID(bid) else {
                throw AppEngineError.invalidBundleID(bid)
            }
            if key == "BundleID", rootMarker {
                nativeMarkerIDs.append(bid)
                nativeWQData.append(entry.data)
                // A WQ manifest declaring Parts declares
                // scope too; identity-only markers do not.
                if dict["Parts"] != nil {
                    nativeWQScope = try Self
                        .wqManifest(from: dict)
                }
            }
            if !declaredIdentities.contains(where: {
                $0.lowercased() == bid.lowercased()
            }) { declaredIdentities.append(bid) }
        }
        if Set(nativeManifestData.compactMap { $0 }).count > 1
            || (nativeManifestData.count > 1
                && nativeManifestData.contains(nil)) {
            throw AppEngineError.unsupportedArchiveFormat(
                "Archive contains multiple differing manifest.json entries; refusing to guess which backup it declares.")
        }
        if Set(nativeWQData.compactMap { $0 }).count > 1
            || (nativeWQData.count > 1
                && nativeWQData.contains(nil)) {
            throw AppEngineError.unsupportedArchiveFormat(
                "Archive contains multiple differing .wqbackup.plist entries; refusing to guess which backup it declares.")
        }
        // Dual manifests in an archive agree whole or
        // refuse, exactly as in a folder (stages 55-57):
        // scope one declares and the other omits is not
        // agreement. An identity-only WQ marker beside a
        // JSON manifest declares no scope to disagree on.
        if let jsonScope = nativeJSONScope,
           let wqScope = nativeWQScope {
            guard jsonScope.bundleID.lowercased()
                    == wqScope.bundleID.lowercased(),
                  Set(jsonScope.parts)
                    == Set(wqScope.parts),
                  jsonScope.kind == wqScope.kind,
                  jsonScope.complete == wqScope.complete,
                  jsonScope.format == wqScope.format,
                  jsonScope.reason == wqScope.reason,
                  jsonScope.takenWhileChanging
                    == wqScope.takenWhileChanging,
                  jsonScope.skippedSpecialFiles
                    == wqScope.skippedSpecialFiles,
                  jsonScope.partHashes
                    == wqScope.partHashes
            else {
                throw AppEngineError.backupManifestInvalid(
                    "Backup manifests disagree (\(jsonScope.bundleID) parts \(jsonScope.parts) vs \(wqScope.bundleID) parts \(wqScope.parts)); refusing to guess which describes this backup.")
            }
        }
        let declaredScope = nativeJSONScope ?? nativeWQScope
        if let nativeID = nativeMarkerIDs.first {
            formatMarkers.append(("native", nativeID))
        }
        guard formatMarkers.count <= 1 else {
            throw AppEngineError.unsupportedArchiveFormat(
                "Archive contains multiple backup formats (\(formatMarkers.map { "\($0.0): \($0.1)" }.joined(separator: ", "))); refusing to guess which one it is.")
        }
        _ = try Self.unambiguousDeclaredBundleID(
            declaredIdentities)

        // 1. IconTweak2 Archive (top-level Info.plist)
        if let infoEntry = byFoldedPath["info.plist"],
           let infoData = infoEntry.data,
           let info = (try? PropertyListSerialization.propertyList(from: infoData, format: nil)) as? [String: Any],
           let descriptor = buildIconTweak2Descriptor(
                info: info,
                format: .iconTweak2Archive,
                sourcePath: url.path,
                // Stage 63: duplicate Keychain.plist
                // entries — inspect read the first while
                // staging drops every copy, so an empty
                // first entry hid a second entry's items
                // behind a verified verdict. Any copy
                // carrying omitted content counts.
                // Stage 64: kind-aware, like ADBK's
                // archiveOmitted — a symlink/special copy
                // carries no data, so selecting its nil
                // data fell back to the empty first copy
                // and hid it again, and a directory-only
                // Keychain.plist (empty tree, zero items)
                // read partial on presence alone.
                keychainData: archiveKeychainData(
                    cleanEntries),
                keychainPresent: cleanEntries.contains {
                    let folded = $0.cleanPath.lowercased()
                    return folded == "keychain.plist"
                        || folded.hasPrefix(
                            "keychain.plist/")
                },
                ignoredEntries: Self
                    .iconTweak2IgnoredEntries(
                        names: cleanEntries.map(\.cleanPath),
                        declaredGroups: info["groups"]
                            as? [String] ?? [])
           ) {
            return [descriptor]
        }

        // 2. Apps Manager .adbk Archive (top-level Binfo.plist)
        if let binfoEntry = byFoldedPath["binfo.plist"],
           let binfoData = binfoEntry.data,
           let binfo = (try? PropertyListSerialization.propertyList(from: binfoData, format: nil)) as? [String: Any],
           let bundleID = binfo["id"] as? String {
            guard AppPathSafety.isValidBundleID(bundleID) else {
                throw AppEngineError.invalidBundleID(bundleID)
            }
            var groups: [String] = []
            var prefMappings: [String: String] = [:]
            var ignored: [String] = []
            var hasDocuments = false
            var hasLibrary = false
            // Stage 63: empty __private_info /
            // __pasteboards__ entries (or empty trees
            // under them) omit nothing; presence alone
            // read partial. Any copy carrying content
            // counts, duplicates included.
            func archiveOmitted(_ root: String) -> Bool {
                cleanEntries.contains { entry, clean in
                    let folded = clean.lowercased()
                    guard folded == root
                            || folded.hasPrefix(root + "/")
                    else { return false }
                    switch entry.kind {
                    case .directory:
                        return false
                    case .regularFile:
                        return keychainOmitted(
                            declared: false, present: true,
                            data: entry.data)
                    case .symlink, .hardlink, .other:
                        return true
                    }
                }
            }
            let privateInfoOmitted =
                archiveOmitted("__private_info")
            let pasteboardsOmitted =
                archiveOmitted("__pasteboards__")

            let dataPrefix = bundleID + "/"
            for (entry, clean) in cleanEntries {
                // Stage 48: entry-name matching folds case;
                // a case-variant bundle folder/pref/groups
                // prefix staged nothing while the descriptor
                // still declared its parts and groups.
                let folded = clean.lowercased()
                if folded == "\(bundleID).plist".lowercased() {
                    prefMappings[clean] =
                        "Library/Preferences/\(bundleID).plist"
                    hasLibrary = true
                } else if folded.hasPrefix(
                    dataPrefix.lowercased()) {
                    let rel = String(clean.dropFirst(dataPrefix.count))
                    let relFolded = rel.lowercased()
                    if relFolded == "documents"
                        || relFolded.hasPrefix("documents/") {
                        hasDocuments = true
                    }
                    if relFolded == "library"
                        || relFolded.hasPrefix("library/") {
                        hasLibrary = true
                    }
                    // Stage 58: app-data entries outside
                    // Documents/Library stage into a tree
                    // no part restores; name them ignored
                    // instead of verifying complete.
                    let relFirst = rel.split(separator: "/")
                        .first.map(String.init) ?? rel
                    if !["documents", "library",
                          AppPathSafety
                            .containerMetadataFileName
                            .lowercased(),
                          AppPathSafety
                            .containerMetadataStandInName
                            .lowercased(),
                          ".ds_store"]
                        .contains(relFirst.lowercased()) {
                        ignored.append(
                            "\(bundleID)/\(relFirst)")
                    }
                } else if folded.hasPrefix(
                    Self.appsManagerGroupsPrefix) {
                    let rest = String(clean.dropFirst(Self.appsManagerGroupsPrefix.count))
                    let firstPart = String(rest.prefix { $0 != "/" })
                    if !rest.contains("/")
                        && firstPart.lowercased()
                            .hasSuffix(".plist") {
                        let gid = String(firstPart.dropLast(".plist".count))
                        prefMappings[clean] = "groups/\(gid)/Library/Preferences/\(gid).plist"
                        // Folded dedup (stage 45): case-variant
                        // group entries are one group on APFS,
                        // not two toggles/restores.
                        if !gid.isEmpty && !groups.contains(where: {
                            $0.lowercased() == gid.lowercased()
                        }) { groups.append(gid) }
                    } else if !firstPart.isEmpty && !firstPart.lowercased().hasSuffix(".plist") && !groups.contains(where: {
                        $0.lowercased() == firstPart.lowercased()
                    }) {
                        groups.append(firstPart)
                    }
                    // Stage 58: group-tree entries staging
                    // drops (dotfiles, stray files) are
                    // named, not silently omitted.
                    if firstPart.hasPrefix(".")
                        && firstPart.lowercased()
                            != ".ds_store" {
                        ignored.append(
                            "___groups___/\(firstPart)")
                    } else if !rest.contains("/")
                        && entry.kind != .directory
                        && !firstPart.lowercased()
                            .hasSuffix(".plist")
                        && !firstPart.isEmpty {
                        ignored.append(
                            "___groups___/\(firstPart)")
                    }
                } else if folded == "__private_info" || folded == "__pasteboards__" {
                    if (folded == "__private_info"
                        ? privateInfoOmitted
                        : pasteboardsOmitted) {
                        ignored.append(clean)
                    }
                } else if folded != "binfo.plist"
                    && folded != ".ds_store"
                    && folded != bundleID.lowercased()
                    && folded != "___groups___" {
                    // Stage 58: stray top-level entries are
                    // dropped by staging; name them.
                    let first = clean.split(separator: "/")
                        .first.map(String.init) ?? clean
                    // Stage 63: an empty private/pasteboard
                    // tree's children name nothing either.
                    let firstFolded = first.lowercased()
                    if firstFolded == "__private_info",
                       !privateInfoOmitted {
                        // Zero content; not an omission.
                    } else if firstFolded
                                == "__pasteboards__",
                              !pasteboardsOmitted {
                        // Zero content; not an omission.
                    } else {
                        ignored.append(first)
                    }
                }
            }
            groups.sort()

            var parts: [String] = []
            if hasDocuments { parts.append("Documents") }
            if hasLibrary { parts.append("Library") }

            return [ImportedBackupDescriptor(
                format: .appsManagerADBK,
                sourcePath: url.path,
                bundleID: bundleID,
                declaredBundleIDs: [bundleID],
                displayName: (binfo["displayName"] as? String) ?? bundleID,
                createdAt: binfo["date"] as? Date,
                groups: groups,
                hasKeychain: privateInfoOmitted,
                parts: parts,
                topLevelPreferenceMappings: prefMappings,
                ignoredEntries: Self.foldedUniqueSorted(ignored),
                defaultMergeSemantics: .preserveExtra
            )]
        }

        // 3. Generic ZIP containing Documents/ and/or Library/ (or App Group backup)
        // Stage 57: identities already declared above
        // (native manifest.json/.wqbackup, metadata)
        // carry into the generic branch; re-deriving
        // them without manifest.json fell back to the
        // archive filename over a declared identity.
        var declaredBundles: [String] = declaredIdentities
        for (entry, clean) in cleanEntries {
            if clean.lowercased().hasPrefix(
                Self.appsManagerGroupsPrefix) { continue }
            let last = (clean as NSString).lastPathComponent
            // Case-folded marker names (stage 50): a
            // ".WQBACKUP.PLIST" declared bundle was hidden
            // and the filename fallback chose the target.
            if last.lowercased()
                == Self.wqManifestFileName.lowercased(),
               let data = entry.data,
               let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
               let bid = dict["BundleID"] as? String {
                guard AppPathSafety.isValidBundleID(bid) else { throw AppEngineError.invalidBundleID(bid) }
                if !declaredBundles.contains(where: {
                    $0.lowercased() == bid.lowercased()
                }) { declaredBundles.append(bid) }
            }
            if (last.lowercased() == AppPathSafety.containerMetadataFileName.lowercased() || last.lowercased() == AppPathSafety.containerMetadataStandInName.lowercased()),
               let data = entry.data,
               let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
               let bid = dict["MCMMetadataIdentifier"] as? String {
                guard AppPathSafety.isValidBundleID(bid) else { throw AppEngineError.invalidBundleID(bid) }
                if !declaredBundles.contains(where: {
                    $0.lowercased() == bid.lowercased()
                }) { declaredBundles.append(bid) }
            }
        }

        // Parts live at the import root staging finds
        // (findAppImportRoot BFS: shallowest level carrying
        // a part tree). A part name nested inside another
        // tree (Group/<gid>/Library, Documents/Library)
        // is that tree's content, not a restorable part —
        // counting it declared a Library staging never
        // copies and hid the Group tree from ignored.
        let groupMarked = byPath.keys.contains(where: {
            $0.lowercased().hasSuffix(
                Self.wqManifestFileName.lowercased())
        }) || !nativeMarkerIDs.isEmpty
        var partOccurrences: [(part: String, depth: Int)] = []
        for (entry, clean) in cleanEntries {
            let comps = clean.split(separator: "/")
                .map { $0.lowercased() }
            for (index, comp) in comps.enumerated() {
                let part: String
                switch comp {
                case "documents": part = "Documents"
                case "library": part = "Library"
                case "group" where groupMarked: part = "Group"
                default: continue
                }
                // A part named only by a file entry is
                // not a part tree staging can copy.
                guard index < comps.count - 1
                    || entry.kind == .directory
                else { continue }
                partOccurrences.append((part, index))
                break
            }
        }
        let importRootDepth = partOccurrences
            .map(\.depth).min()
        var parts = Set<String>()
        if let importRootDepth {
            for occurrence in partOccurrences
            where occurrence.depth == importRootDepth {
                parts.insert(occurrence.part)
            }
        }
        guard !parts.isEmpty else {
            throw AppEngineError.unsupportedArchiveFormat("Archive contains no Documents, Library, Info.plist, or Binfo.plist")
        }

        let fallbackID = url.deletingPathExtension().lastPathComponent
        // Stage 55: disagreeing identity markers are an
        // ambiguous target, never first-in-entry-order.
        let bundleID = try Self.unambiguousDeclaredBundleID(
            declaredBundles) ?? fallbackID
        guard AppPathSafety.isValidBundleID(bundleID) else {
            throw AppEngineError.invalidBundleID(bundleID)
        }
        // Stage 58: a declared manifest scope replaces
        // entry-derived parts. A declared part with no
        // entries is missing, not silently undeclared;
        // an entry part the manifest never declared is
        // named ignored below, not restored beyond the
        // declared scope.
        var descriptorParts = parts.sorted()
        var mergeSemantics = BackupMergeSemantics.preserveExtra
        if let declaredScope {
            try Self.validateDeclaredManifestScope(
                declaredScope, bundleID: bundleID)
            for part in declaredScope.parts {
                // Present means a part tree at the import
                // root (same depth rule as entry-derived
                // parts): a same-named tree nested inside
                // another tree stages nothing.
                let present = partOccurrences.contains {
                    $0.part == part
                        && $0.depth == importRootDepth
                }
                guard present else {
                    throw AppEngineError.missingBackupParts(
                        "Backup part \(part) is missing")
                }
            }
            descriptorParts = Self.canonicalParts(
                declaredScope.parts)
            mergeSemantics = declaredScope
                .purgesMissingPartsByDefault
                ? .exactRestore : .preserveExtra
        }
        // Stage 59: descriptor parts are the parts staging
        // can restore into this target kind. A group
        // identity over Documents/Library staged nothing
        // (findGroupImportRoot) after a reviewed plan, and
        // app/group part trees beside the real part were
        // carried as descriptor parts staging never
        // copies. Normalize to the target kind; the other
        // trees are named ignored below.
        if AppPathSafety.isGroupID(bundleID) {
            guard descriptorParts.contains(
                AppPathSafety.groupBackupPartName) else {
                throw AppEngineError.missingBackupParts(
                    "App Group backup part Group is missing")
            }
            descriptorParts = [
                AppPathSafety.groupBackupPartName]
        } else {
            descriptorParts = descriptorParts.filter {
                $0 != AppPathSafety.groupBackupPartName
            }
            guard !descriptorParts.isEmpty else {
                throw AppEngineError.missingBackupParts(
                    "Backup contains no Documents or Library part")
            }
        }
        return [ImportedBackupDescriptor(
            format: .genericZip,
            sourcePath: url.path,
            bundleID: bundleID,
            declaredBundleIDs: declaredBundles.isEmpty ? [bundleID] : declaredBundles,
            displayName: LaunchServicesStoreParser.builtinSystemNames[bundleID] ?? bundleID,
            parts: descriptorParts,
            // Stage 57: entries outside the restored
            // parts (a ___groups___ tree with no Binfo,
            // stray top-level files) were dropped with
            // ignoredEntries empty, so the restore
            // verified complete over them — the folder
            // generic branch already names its ignored
            // entries, and the warning makes it partial.
            ignoredEntries: Self.genericArchiveIgnoredEntries(
                cleanPaths: cleanEntries.map(\.cleanPath),
                keptParts: Set(descriptorParts))
                + ((declaredScope?.skippedSpecialFiles ?? 0) > 0
                    ? [Self.skippedSpecialsName(
                        declaredScope?.skippedSpecialFiles ?? 0)]
                    : []),
            defaultMergeSemantics: mergeSemantics
        )]
    }

    /// Top-level (or single-wrapper-root) archive entries
    /// the generic restore does not stage, folded-kept
    /// like `detectGenericIgnoredEntries` for folders.
    static func genericArchiveIgnoredEntries(
        cleanPaths: [String],
        keptParts: Set<String> = [
            "Documents", "Library", "Group"]
    ) -> [String] {
        // Stage 58: only parts the descriptor actually
        // restores are kept. A Group tree with no marker
        // making it a part (or a part tree outside a
        // declared manifest scope) was kept here while
        // staging dropped it, verifying complete over it.
        var kept: Set<String> = Set(
            keptParts.map { $0.lowercased() })
        kept.formUnion([
            wqManifestFileName.lowercased(),
            manifestFileName.lowercased(),
            listingFileName.lowercased(),
            AppPathSafety.containerMetadataFileName
                .lowercased(),
            AppPathSafety.containerMetadataStandInName
                .lowercased(),
            ".ds_store",
        ])
        // The shallowest prefix beside a part is the
        // import root; its other children are ignored,
        // as is everything outside it.
        var roots: [String] = []
        for clean in cleanPaths {
            let comps = clean.split(separator: "/")
                .map(String.init)
            for index in comps.indices
            where ["documents", "library", "group"]
                .contains(comps[index].lowercased()) {
                let root = comps[..<index]
                    .joined(separator: "/")
                if !roots.contains(where: {
                    $0.lowercased() == root.lowercased()
                }) { roots.append(root) }
                break
            }
        }
        let shallowest = roots.map {
            $0.isEmpty
                ? 0
                : $0.split(separator: "/").count
        }.min() ?? 0
        let importRoots = roots.filter {
            ($0.isEmpty
                ? 0
                : $0.split(separator: "/").count)
                == shallowest
        }
        var ignored: [String] = []
        func note(_ name: String) {
            if !ignored.contains(where: {
                $0.lowercased() == name.lowercased()
            }) { ignored.append(name) }
        }
        for clean in cleanPaths {
            let comps = clean.split(separator: "/")
                .map(String.init)
            guard let first = comps.first else { continue }
            if importRoots.count == 1,
               let root = importRoots.first,
               !root.isEmpty {
                let rootComps = root.split(separator: "/")
                    .map(String.init)
                if comps.count > rootComps.count,
                   zip(comps, rootComps).allSatisfy({ pair in
                       pair.0.lowercased()
                           == pair.1.lowercased()
                   }) {
                    let child = comps[rootComps.count]
                    if !kept.contains(child.lowercased()) {
                        note(root + "/" + child)
                    }
                    continue
                }
                // Stage 61: the whole wrapper chain is
                // kept content, not just its ends. An
                // ancestor directory entry, or a marker
                // at an intermediate wrapper, was named
                // ignored (as the top wrapper itself),
                // making a normal multi-level wrapped
                // backup read partial; a stray beside an
                // intermediate level was named as that
                // wrapper instead of itself. Mirror the
                // folder sibling rule: name the sibling
                // at the level where the entry leaves
                // the chain; markers on the chain are
                // identity/scope declarations.
                let shared = zip(comps, rootComps)
                    .prefix { pair in
                        pair.0.lowercased()
                            == pair.1.lowercased()
                    }.count
                if shared == comps.count {
                    continue
                }
                if shared == rootComps.count {
                    continue
                }
                let sibling = comps[...shared]
                    .joined(separator: "/")
                let markers: Set<String> = [
                    wqManifestFileName.lowercased(),
                    manifestFileName.lowercased(),
                    listingFileName.lowercased(),
                    AppPathSafety
                        .containerMetadataFileName
                        .lowercased(),
                    AppPathSafety
                        .containerMetadataStandInName
                        .lowercased(),
                    ".ds_store",
                ]
                if comps.count == shared + 1,
                   markers.contains(
                       comps[shared].lowercased()) {
                    continue
                }
                note(sibling)
            } else if !kept.contains(first.lowercased()) {
                note(first)
            }
        }
        return ignored.sorted()
    }

    // MARK: - Staging Helpers

    private func stageADBKArchive(
        archiveURL: URL,
        bundleID: String,
        dataRoot: URL,
        groupsContainerRoot: URL,
        groupRoots: inout [String: URL],
        cancellation: AppCancellationToken?
    ) throws -> (skipped: Int, excluded: [String]) {
        let dataPrefix = bundleID + "/"
        let prefPrefix = "Library/Preferences/"
        // Folded (stage 50): case-variant group entries
        // are one APFS staging directory, not two
        // groupRoots keys for it.
        var createdGroups: [String] = []
        func noteCreatedGroup(_ gid: String) {
            if !createdGroups.contains(where: {
                $0.lowercased() == gid.lowercased()
            }) { createdGroups.append(gid) }
        }

        var excluded: [String] = []
        let res = try ArchiveEngine.extractMapped(
            from: archiveURL,
            allowedRootPaths: [dataRoot.path, groupsContainerRoot.path],
            maxTotalBytes: maxArchiveExtractBytes,
            cancellation: cancellation,
            onMappedOut: { clean, entry in
                // Stage 63: name excluded content inside
                // the app/group tree (see stageBackup).
                guard entry.kind == .regularFile,
                      entry.size > 0 else { return }
                let folded = clean.lowercased()
                let rel: String?
                if folded.hasPrefix(dataPrefix.lowercased()) {
                    rel = String(clean.dropFirst(dataPrefix.count))
                } else if folded.hasPrefix(
                    Self.appsManagerGroupsPrefix) {
                    let rest = String(clean.dropFirst(
                        Self.appsManagerGroupsPrefix.count))
                    rel = rest.firstIndex(of: "/").map {
                        String(rest[rest.index(after: $0)...])
                    }
                } else {
                    rel = nil
                }
                if let rel,
                   let name = Self.excludedImportName(rel) {
                    excluded.append(name)
                }
            }
        ) { clean in
            // Stage 48: entry-name matching folds case (see
            // inspect); destinations use canonical spelling.
            let folded = clean.lowercased()
            // Top-level <bundleID>.plist -> Library/Preferences/<bundleID>.plist
            if folded == "\(bundleID).plist".lowercased() {
                return dataRoot.appendingPathComponent(
                    prefPrefix + "\(bundleID).plist").path
            }
            // <bundleID>/<rel> -> data/<rel>
            if folded.hasPrefix(dataPrefix.lowercased()) {
                let rel = String(clean.dropFirst(dataPrefix.count))
                guard !rel.isEmpty, !Self.isExcludedImportRelativePath(rel) else { return nil }
                return dataRoot.appendingPathComponent(rel).path
            }
            // ___groups___/<groupID>.plist or ___groups___/<groupID>/<rel>
            if folded.hasPrefix(Self.appsManagerGroupsPrefix) {
                let rest = String(clean.dropFirst(Self.appsManagerGroupsPrefix.count))
                guard !rest.isEmpty else { return nil }
                if !rest.contains("/")
                    && rest.lowercased().hasSuffix(".plist") {
                    let groupID = String(rest.dropLast(".plist".count))
                    guard AppPathSafety.isValidBundleID(groupID) else { return nil }
                    noteCreatedGroup(groupID)
                    return groupsContainerRoot
                        .appendingPathComponent(groupID, isDirectory: true)
                        .appendingPathComponent(
                            prefPrefix + "\(groupID).plist")
                        .path
                }
                guard let slashIdx = rest.firstIndex(of: "/") else { return nil }
                let groupID = String(rest[..<slashIdx])
                let rel = String(rest[rest.index(after: slashIdx)...])
                guard AppPathSafety.isValidBundleID(groupID),
                      !rel.isEmpty,
                      !Self.isExcludedImportRelativePath(rel) else {
                    return nil
                }
                noteCreatedGroup(groupID)
                return groupsContainerRoot
                    .appendingPathComponent(groupID, isDirectory: true)
                    .appendingPathComponent(rel)
                    .path
            }
            return nil
        }

        for gid in createdGroups {
            let dir = groupsContainerRoot.appendingPathComponent(gid, isDirectory: true)
            if FileManager.default.fileExists(atPath: dir.path) {
                groupRoots[gid] = dir
            }
        }
        return (res.skippedSymlinks, excluded)
    }

    /// Returns the count of entries the filtered copy
    /// skipped (symlinks/special files), so the staged
    /// receipt's skipped count is honest for folder
    /// imports too, not just archives (stage 45).
    private func stageUnpackedADBK(
        sourceDir: URL,
        bundleID: String,
        dataRoot: URL,
        groupsContainerRoot: URL,
        groupRoots: inout [String: URL]
    ) throws -> (skipped: Int, excluded: [String]) {
        let fm = FileManager.default
        var skipped = 0
        var excluded: [String] = []
        let appDataSrc = sourceDir.appendingPathComponent(bundleID, isDirectory: true)
        if fm.fileExists(atPath: appDataSrc.path) {
            let copied = try copyFilteredImportTree(from: appDataSrc.path, to: dataRoot.path)
            skipped += copied.skipped
            excluded += copied.excluded
        }
        let topPref = sourceDir.appendingPathComponent("\(bundleID).plist")
        if fm.fileExists(atPath: topPref.path) {
            let prefDst = dataRoot.appendingPathComponent("Library/Preferences/\(bundleID).plist")
            try fm.createDirectory(at: prefDst.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Bounded no-follow read (stage 45):
            // Data(contentsOf:) followed a planted symlink
            // out of the picked folder and blocked forever
            // on a planted FIFO.
            guard let data = readBoundedData(
                atPath: topPref.path, maxBytes: 64 * 1024 * 1024)
            else {
                throw AppEngineError.ioFailed(
                    "Cannot read \(bundleID).plist for import")
            }
            try data.write(to: prefDst, options: .atomic)
        }

        let groupsSrc = sourceDir.appendingPathComponent("___groups___", isDirectory: true)
        // Existing but unreadable is a failure, not
        // "no groups" (stage 45, as inspect).
        let items: [String]
        if fm.fileExists(atPath: groupsSrc.path) {
            items = try fm.contentsOfDirectory(
                atPath: groupsSrc.path)
        } else {
            items = []
        }
        for item in items.sorted() where !item.hasPrefix(".") {
            if item.lowercased().hasSuffix(".plist") {
                let gid = String(item.dropLast(".plist".count))
                guard AppPathSafety.isValidBundleID(gid) else { continue }
                let gDir = groupsContainerRoot.appendingPathComponent(gid, isDirectory: true)
                let prefDst = gDir.appendingPathComponent("Library/Preferences/\(gid).plist")
                try fm.createDirectory(at: prefDst.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard let data = readBoundedData(
                    atPath: groupsSrc.appendingPathComponent(item).path,
                    maxBytes: 64 * 1024 * 1024)
                else {
                    throw AppEngineError.ioFailed(
                        "Cannot read group preferences \(item) for import")
                }
                try data.write(to: prefDst, options: .atomic)
                groupRoots[gid] = gDir
            } else {
                let gSrc = groupsSrc.appendingPathComponent(item, isDirectory: true)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: gSrc.path, isDirectory: &isDir), isDir.boolValue,
                   AppPathSafety.isValidBundleID(item) {
                    let gDir = groupsContainerRoot.appendingPathComponent(item, isDirectory: true)
                    let copied = try copyFilteredImportTree(from: gSrc.path, to: gDir.path)
                    skipped += copied.skipped
                    excluded += copied.excluded
                    groupRoots[item] = gDir
                }
            }
        }
        return (skipped, excluded)
    }

    private func extractContainerArchive(
        archiveURL: URL,
        into destinationRoot: URL,
        cancellation: AppCancellationToken?
    ) throws -> (
        extractedFiles: Int, skippedSymlinks: Int,
        excluded: [String]
    ) {
        var excluded: [String] = []
        let res = try ArchiveEngine.extractMapped(
            from: archiveURL,
            allowedRootPaths: [destinationRoot.path],
            maxTotalBytes: maxArchiveExtractBytes,
            cancellation: cancellation,
            onMappedOut: { clean, entry in
                if entry.kind == .regularFile,
                   entry.size > 0,
                   let name = Self.excludedImportName(clean) {
                    excluded.append(name)
                }
            }
        ) { clean in
            guard !Self.isExcludedImportRelativePath(clean) else { return nil }
            return destinationRoot.appendingPathComponent(clean).path
        }
        return (res.extractedFiles, res.skippedSymlinks, excluded)
    }

    /// Returns skipped symlink/special count. An
    /// unstatable entry throws (stage 45): silently
    /// dropping it staged a tree the restore then
    /// verified as complete. Regular files copy by
    /// descriptor (O_NOFOLLOW|O_NONBLOCK + fstat), so a
    /// symlink/FIFO swapped in after the lstat is
    /// neither followed nor blocked on.
    private func copyFilteredImportTree(
        from srcPath: String, to dstPath: String
    ) throws -> (skipped: Int, excluded: [String]) {
        let fm = FileManager.default
        var skipped = 0
        var excluded: [String] = []
        try fm.createDirectory(atPath: dstPath, withIntermediateDirectories: true)
        let rels = try TreeSignatureEngine.sortedRelativePaths(at: srcPath)
        for rel in rels {
            if Self.isExcludedImportRelativePath(rel) {
                // Stage 63: name excluded content (see
                // stageBackup); an empty excluded tree is
                // zero content, not an omission.
                // Stage 64: an excluded symlink/special
                // is dropped content too — the archive
                // form counts it skipped, the folder form
                // neither counted nor named it, so an
                // unpacked ADBK whose Library/Caches held
                // only a link verified complete. Count it
                // skipped, exactly as the archive does;
                // an unstatable excluded entry throws,
                // like a kept one, instead of vanishing.
                let src = (srcPath as NSString)
                    .appendingPathComponent(rel)
                guard case .success(let st) =
                        PosixStat.lstat(path: src) else {
                    throw AppEngineError.ioFailed(
                        "Cannot inspect \(rel) for import")
                }
                if st.isRegular, st.logicalSize > 0,
                   let name = Self.excludedImportName(rel) {
                    excluded.append(name)
                } else if !st.isDirectory,
                          !st.isRegular {
                    skipped += 1
                }
                continue
            }
            let src = (srcPath as NSString).appendingPathComponent(rel)
            let dst = (dstPath as NSString).appendingPathComponent(rel)
            guard case .success(let st) = PosixStat.lstat(path: src) else {
                throw AppEngineError.ioFailed(
                    "Cannot inspect \(rel) for import")
            }
            if st.isDirectory {
                try fm.createDirectory(atPath: dst, withIntermediateDirectories: true)
            } else if st.isRegular {
                try fm.createDirectory(atPath: (dst as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try Self.copyRegularFileNoFollow(from: src, to: dst)
            } else {
                skipped += 1
            }
        }
        return (skipped, excluded)
    }

    static func copyRegularFileNoFollow(
        from src: String, to dst: String
    ) throws {
        let fd = src.withCString {
            Darwin.open(
                $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK
                    | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw AppEngineError.ioFailed(
                "Cannot open \(src) for import")
        }
        defer { Darwin.close(fd) }
        guard case .success(let st) = PosixStat.fstat(fd: fd),
              st.isRegular else {
            throw AppEngineError.ioFailed(
                "Import source is not a regular file: \(src)")
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(fd, $0.baseAddress, $0.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw AppEngineError.ioFailed(
                    "Cannot read \(src) for import")
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        try data.write(
            to: URL(fileURLWithPath: dst), options: .atomic)
    }

    public static func isExcludedImportRelativePath(_ relative: String) -> Bool {
        // Case-folded (stage 41): APFS is case-insensitive,
        // so "library/caches/…" in an imported archive is
        // the excluded Library/Caches, not a distinct tree
        // to stage and restore.
        let folded = relative.lowercased()
        let first = folded.split(separator: "/").first.map(String.init) ?? folded
        if excludedImportTopLevel.contains(where: {
            $0.lowercased() == first
        }) { return true }
        return excludedImportPrefixes.contains {
            let prefix = $0.lowercased()
            return folded == prefix || folded.hasPrefix(prefix + "/")
        }
    }

    /// Canonical name of the excluded tree a relative
    /// path belongs to, for the stage-63 omission
    /// warning. Container metadata is an identity
    /// marker, not omitted content.
    static func excludedImportName(
        _ relative: String
    ) -> String? {
        let folded = relative.lowercased()
        for prefix in excludedImportPrefixes
        where folded == prefix.lowercased()
            || folded.hasPrefix(prefix.lowercased() + "/") {
            return prefix
        }
        let first = folded.split(separator: "/")
            .first.map(String.init) ?? folded
        if first
            == AppPathSafety.containerMetadataFileName
                .lowercased()
            || first
                == AppPathSafety
                    .containerMetadataStandInName
                    .lowercased() {
            return nil
        }
        return excludedImportTopLevel.first {
            $0.lowercased() == first
        }
    }

    // MARK: - Root Discovery & Validation Helpers (WQAppsSupport.h)

    /// Wrapper-chain roots from `importRoot` up to and
    /// including `sourceRoot` (just the import root when
    /// it is not nested under the source).
    static func chainRoots(
        from importRoot: String, upTo sourceRoot: String
    ) -> [String] {
        var roots = [importRoot]
        guard importRoot != sourceRoot,
              importRoot.hasPrefix(sourceRoot + "/")
        else { return roots }
        var level = importRoot
        while level != sourceRoot {
            level = (level as NSString)
                .deletingLastPathComponent
            roots.append(level)
        }
        return roots
    }

    private func findAppImportRoot(in dir: String) throws -> String {
        let fm = FileManager.default
        var level = [dir]
        for _ in 0...3 where !level.isEmpty {
            var found: [String] = []
            var next: [String] = []
            for candidate in level {
                let hasDocs = isDirectory((candidate as NSString).appendingPathComponent("Documents"))
                let hasLib = isDirectory((candidate as NSString).appendingPathComponent("Library"))
                // Stage 60: a root carrying app parts
                // beside a Group tree and identity marker
                // is an app import root (the Group tree is
                // named ignored); skipping it made the
                // archive form inspect as an app backup
                // that could never stage. Only a
                // group-only candidate is skipped, so a
                // group container's inner Documents is
                // never mistaken for an app root.
                if isGroupBackupDirectory(candidate),
                   !hasDocs, !hasLib { continue }
                if hasDocs || hasLib {
                    found.append(candidate)
                    continue
                }
                let children = ((try? fm.contentsOfDirectory(atPath: candidate)) ?? []).sorted()
                for name in children where !name.hasPrefix(".") && name.lowercased() != "__macosx" {
                    let child = (candidate as NSString).appendingPathComponent(name)
                    if isDirectory(child) { next.append(child) }
                }
            }
            if found.count == 1 { return found[0] }
            if found.count > 1 {
                let rels = found.map { $0.replacingOccurrences(of: dir + "/", with: "") }
                throw AppEngineError.ambiguousImportRoot(rels)
            }
            level = next
        }
        throw AppEngineError.missingBackupParts("No Documents or Library folder found inside backup.")
    }

    private func findGroupImportRoot(in dir: String) throws -> String {
        let fm = FileManager.default
        // Stage 60: the identity/scope marker may sit at
        // an ancestor of the Group tree (a wrapped zip:
        // marker at the root, Group under a wrapper) —
        // the archive inspector accepts that shape, so
        // staging must find the same root instead of
        // refusing a descriptor inspect produced.
        var level: [(path: String, ancestorMarker: Bool)] =
            [(dir, false)]
        for _ in 0...3 where !level.isEmpty {
            var found: [String] = []
            var next: [(path: String, ancestorMarker: Bool)] = []
            for candidate in level {
                let markerHere = isRegularFile(
                    (candidate.path as NSString)
                        .appendingPathComponent(
                            Self.wqManifestFileName))
                    || isRegularFile(
                        (candidate.path as NSString)
                            .appendingPathComponent(
                                Self.manifestFileName))
                let hasGroup = isDirectory(
                    (candidate.path as NSString)
                        .appendingPathComponent(
                            AppPathSafety.groupBackupPartName))
                if hasGroup
                    && (markerHere
                        || candidate.ancestorMarker) {
                    found.append(candidate.path)
                    continue
                }
                let children = ((try? fm.contentsOfDirectory(atPath: candidate.path)) ?? []).sorted()
                for name in children where !name.hasPrefix(".") && name.lowercased() != "__macosx" {
                    let child = (candidate.path as NSString).appendingPathComponent(name)
                    if isDirectory(child) {
                        next.append((
                            child,
                            candidate.ancestorMarker
                                || markerHere))
                    }
                }
            }
            if found.count == 1 { return found[0] }
            if found.count > 1 {
                let rels = found.map { $0.replacingOccurrences(of: dir + "/", with: "") }
                throw AppEngineError.ambiguousImportRoot(rels)
            }
            level = next
        }
        throw AppEngineError.missingBackupParts("No App Group backup found inside source.")
    }

    private func isGroupBackupDirectory(_ dir: String) -> Bool {
        let hasGroupDir = isDirectory((dir as NSString).appendingPathComponent(AppPathSafety.groupBackupPartName))
        let hasManifest = isRegularFile((dir as NSString).appendingPathComponent(Self.wqManifestFileName))
            || isRegularFile((dir as NSString).appendingPathComponent(Self.manifestFileName))
        return hasGroupDir && hasManifest
    }

    /// The one declared bundle identity, or nil when none is
    /// declared. Several folded-distinct declarations are an
    /// ambiguous target identity (stage 55): the markers
    /// disagree about whose data this is, so no container
    /// may be guessed from their order.
    static func unambiguousDeclaredBundleID(
        _ declared: [String]
    ) throws -> String? {
        var distinct: [String] = []
        for id in declared
        where !distinct.contains(where: {
            $0.lowercased() == id.lowercased()
        }) {
            distinct.append(id)
        }
        guard distinct.count <= 1 else {
            throw AppEngineError.unsupportedArchiveFormat(
                "Backup declares multiple bundle identifiers (\(distinct.sorted().joined(separator: ", "))); refusing to guess which container it belongs to.")
        }
        return distinct.first
    }

    private func readDeclaredBundles(in root: String) throws -> [String] {
        var ids: [String] = []
        let sources: [(String, String)] = [
            (Self.wqManifestFileName, "BundleID"),
            (AppPathSafety.containerMetadataFileName, "MCMMetadataIdentifier"),
            (AppPathSafety.containerMetadataStandInName, "MCMMetadataIdentifier")
        ]
        for (fileName, key) in sources {
            let filePath = (root as NSString).appendingPathComponent(fileName)
            // Stage 58: a marker present as a symlink,
            // directory, or special file is present but
            // invalid, not absent — skipping it guessed
            // the folder-name target over its declaration
            // (the archive root-marker rule, stage 57).
            guard case .success(let markerStat) =
                    PosixStat.lstat(path: filePath)
            else { continue }
            guard markerStat.isRegular else {
                throw AppEngineError.backupManifestInvalid(
                    "\(fileName) declares no bundle identifier")
            }
            // Stage 57: a present identity marker with no
            // readable identifier is invalid, not absent —
            // the folder-name fallback guessed a target
            // over a marker that declared somebody.
            guard let plist = AppPathSafety.readPlistDictionary(
                      atPath: filePath),
                  let value = plist[key] as? String else {
                throw AppEngineError.backupManifestInvalid(
                    "\(fileName) declares no bundle identifier")
            }
            guard AppPathSafety.isValidBundleID(value) else {
                throw AppEngineError.invalidBundleID(value)
            }
            if !ids.contains(where: {
                $0.lowercased() == value.lowercased()
            }) { ids.append(value) }
        }
        // Stage 57: manifest.json at a generic import
        // root declares the native identity too; only
        // the top-level native branch read it, so a
        // nested native backup restored generic into
        // the folder-name guess.
        let manifestPath = (root as NSString)
            .appendingPathComponent(Self.manifestFileName)
        if case .success(let manifestStat) =
                PosixStat.lstat(path: manifestPath),
           !manifestStat.isRegular {
            throw AppEngineError.backupManifestInvalid(
                "manifest.json declares no valid bundle identifier")
        }
        if isRegularFile(manifestPath) {
            guard let data = readBoundedData(
                      atPath: manifestPath,
                      maxBytes: Self.maxManifestBytes),
                  let dict = (try? JSONSerialization
                      .jsonObject(with: data))
                      as? [String: Any],
                  let value = dict["bundleID"] as? String,
                  AppPathSafety.isValidBundleID(value)
            else {
                throw AppEngineError.backupManifestInvalid(
                    "manifest.json declares no valid bundle identifier")
            }
            if !ids.contains(where: {
                $0.lowercased() == value.lowercased()
            }) { ids.append(value) }
        }
        return ids
    }

    private func buildIconTweak2Descriptor(
        info: [String: Any],
        format: BackupSourceFormat,
        sourcePath: String,
        keychainData: Data?,
        keychainPresent: Bool,
        ignoredEntries: [String] = []
    ) -> ImportedBackupDescriptor? {
        guard let bundleID = info["id"] as? String, AppPathSafety.isValidBundleID(bundleID) else { return nil }
        // Stage 45: groups are path components at stage
        // time; an Info.plist group like "../../x" must
        // never reach a path join. Stage 46: invalid
        // entries are carried (stageBackup skips them
        // before any join) so the plan names them dropped
        // and the restore reads partial; dropping them
        // here verified a restore missing a declared
        // group. Case variants fold to one group.
        var groups: [String] = []
        for groupID in info["groups"] as? [String] ?? [] {
            if !groupID.isEmpty,
               !groups.contains(where: {
                   $0.lowercased() == groupID.lowercased()
               }) {
                groups.append(groupID)
            }
        }
        let version = (info["version"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // Stage 62: keychain content present in the
        // backup is omitted from every restore/export
        // whether or not Info.plist declares it, and a
        // declared keychain with no file is missing
        // declared content — gating the warning on
        // declaration AND a readable non-empty array
        // dropped both shapes unnamed behind a verified
        // verdict (Keychain.plist is kept, never ignored).
        let hasKeychain = keychainOmitted(
            declared: info["keychain"] as? Bool == true,
            present: keychainPresent,
            data: keychainData)
        return ImportedBackupDescriptor(
            format: format,
            sourcePath: sourcePath,
            bundleID: bundleID,
            declaredBundleIDs: [bundleID],
            displayName: (info["displayName"] as? String) ?? bundleID,
            createdAt: info["date"] as? Date,
            version: version,
            groups: groups,
            hasKeychain: hasKeychain,
            parts: ["Documents", "Library"],
            ignoredEntries: ignoredEntries,
            defaultMergeSemantics: .preserveExtra
        )
    }

    /// Stage 58: IconTweak2 staging restores only
    /// Data.tar.gz plus declared Group archives; stray
    /// entries and undeclared group archives were
    /// dropped unnamed, verifying complete over them.
    static func iconTweak2IgnoredEntries(
        names: [String], declaredGroups: [String]
    ) -> [String] {
        var kept: Set<String> = [
            "info.plist", "data.tar.gz",
            "keychain.plist", ".ds_store",
        ]
        for groupID in declaredGroups {
            kept.insert(
                "group-\(groupID).tar.gz".lowercased())
        }
        var ignored: [String] = []
        for name in names {
            let first = name.split(separator: "/")
                .first.map(String.init) ?? name
            if kept.contains(first.lowercased()) {
                // Stage 65: Keychain.plist children are
                // covered content-aware by the keychain
                // verdict, never also named ignored.
                if name.contains("/"),
                   first.lowercased()
                       != "keychain.plist" {
                    ignored.append(name)
                }
            } else {
                ignored.append(first)
            }
        }
        return foldedUniqueSorted(ignored)
    }

    /// Whether keychain content this backup carries (or
    /// declares) will be omitted: a present file whose
    /// content is non-empty, unreadable/over-cap (nil
    /// data), or not an empty collection; or a declared
    /// keychain with no file at all. A present empty
    /// array/dictionary is zero items, not an omission.
    private func keychainOmitted(
        declared: Bool, present: Bool, data: Data?
    ) -> Bool {
        guard present else { return declared }
        guard let data else { return true }
        guard !data.isEmpty else { return false }
        if let parsed = try? PropertyListSerialization
            .propertyList(from: data, format: nil) {
            if let array = parsed as? [Any] {
                return !array.isEmpty
            }
            if let dict = parsed as? [String: Any] {
                return !dict.isEmpty
            }
            if let string = parsed as? String {
                return !string.isEmpty
            }
        }
        return true
    }

    /// Stage 64: keychain data for the descriptor
    /// verdict from every Keychain.plist archive copy.
    /// Any copy carrying omitted content (non-empty
    /// regular file, symlink/hardlink/special) yields
    /// nil data with presence, which keychainOmitted
    /// reads as omitted; copies that are only empty
    /// files/collections or directory entries omit
    /// nothing and yield empty data; no copy yields
    /// nil with absence, so a declared keychain still
    /// counts as missing.
    private func archiveKeychainData(
        _ cleanEntries: [(entry: ArchiveEntry, cleanPath: String)]
    ) -> Data? {
        // Stage 65: children of a Keychain.plist tree
        // are copies too — the folder form reads the
        // whole tree, so an archive child carrying items
        // counts here (and is not also named ignored),
        // while an empty-collection child omits nothing
        // instead of naming a false partial.
        let copies = cleanEntries.filter {
            let folded = $0.cleanPath.lowercased()
            return folded == "keychain.plist"
                || folded.hasPrefix("keychain.plist/")
        }
        guard !copies.isEmpty else { return nil }
        let omitted = copies.contains { copy in
            switch copy.entry.kind {
            case .directory:
                return false
            case .regularFile:
                return keychainOmitted(
                    declared: false, present: true,
                    data: copy.entry.data)
            case .symlink, .hardlink, .other:
                return true
            }
        }
        return omitted ? nil : Data()
    }

    /// Stage 64: folder form of the same rule — a
    /// Keychain.plist (or IconTweak stamp plist) that
    /// is an empty directory tree omits nothing, like
    /// an empty file; a tree carrying content, a
    /// symlink/special, or an over-cap file stays
    /// unreadable presence (nil data).
    private func folderKeychainData(
        atPath path: String
    ) -> Data? {
        if let data = readBoundedData(
            atPath: path,
            maxBytes: Self.maxManifestBytes) {
            return data
        }
        if isDirectory(path),
           !omittedContentPresent(atPath: path) {
            return Data()
        }
        return nil
    }

    private func parseWQBackupPlist(at url: URL) throws -> AppBackupManifest {
        guard let dict = AppPathSafety.readPlistDictionary(
                atPath: url.path, maxBytes: Self.maxManifestBytes)
        else {
            throw AppEngineError.backupManifestInvalid("Unable to decode .wqbackup.plist")
        }
        return try Self.wqManifest(from: dict)
    }

    static func wqManifest(
        from dict: [String: Any]
    ) throws -> AppBackupManifest {
        guard let complete = dict["Complete"] as? Bool,
              let format = dict["Format"] as? Int,
              let bundleID = dict["BundleID"] as? String,
              let created = dict["Created"] as? Date,
              let parts = dict["Parts"] as? [String] else {
            throw AppEngineError.backupManifestInvalid("Required fields missing in .wqbackup.plist")
        }
        return AppBackupManifest(
            format: format,
            complete: complete,
            bundleID: bundleID,
            created: created,
            reason: dict["Reason"] as? String,
            sequence: dict["Sequence"] as? Int,
            name: AppPathSafety.cleanBackupName(dict["Name"] as? String),
            kind: dict["Kind"] as? String,
            parts: parts,
            partHashes: dict["PartHashes"] as? [String: String],
            takenWhileChanging: (dict["TakenWhileChanging"] as? Bool) ?? false,
            skippedSpecialFiles: dict["SkippedSpecialFiles"] as? Int
        )
    }

    private func detectAvailableParts(in root: String) -> [String] {
        var parts: [String] = []
        if isDirectory((root as NSString).appendingPathComponent("Documents")) { parts.append("Documents") }
        if isDirectory((root as NSString).appendingPathComponent("Library")) { parts.append("Library") }
        return parts
    }

    /// Whether a kept-but-never-staged entry actually
    /// carries omitted content: a regular file whose
    /// content is non-empty / unreadable / not an empty
    /// collection, a tree holding a non-empty file, or a
    /// symlink/special (unreadable presence). An absent,
    /// zero-byte, empty-collection, or empty-tree entry
    /// omits nothing (stages 62-63).
    private func omittedContentPresent(
        atPath path: String
    ) -> Bool {
        guard case .success(let st) =
                PosixStat.lstat(path: path)
        else { return false }
        if st.isRegular {
            return keychainOmitted(
                declared: false, present: true,
                data: readBoundedData(
                    atPath: path,
                    maxBytes: Self.maxManifestBytes))
        }
        guard st.isDirectory else { return true }
        guard let rels = try? TreeSignatureEngine
                .sortedRelativePaths(at: path)
        else { return true }
        for rel in rels {
            let child = (path as NSString)
                .appendingPathComponent(rel)
            guard case .success(let childStat) =
                    PosixStat.lstat(path: child)
            else { return true }
            // Stage 65: content-aware like the archive
            // form — a tree whose only file is an empty
            // collection omits nothing; size alone made
            // the folder form read partial where the
            // archive verified clean.
            if childStat.isRegular,
               keychainOmitted(
                   declared: false, present: true,
                   data: readBoundedData(
                       atPath: child,
                       maxBytes: Self.maxManifestBytes)) {
                return true
            }
            if !childStat.isDirectory,
               !childStat.isRegular {
                return true
            }
        }
        return false
    }

    /// Stage 58: every entry ADBK staging drops is
    /// named — stray top-level entries, app-data trees
    /// outside Documents/Library, and group-tree
    /// dotfiles/stray files verified complete before.
    private func detectADBKIgnoredEntries(
        in dir: String, bundleID: String
    ) -> [String] {
        let fm = FileManager.default
        var ignored: [String] = []
        let keptTop: Set<String> = [
            "binfo.plist", bundleID.lowercased(),
            "___groups___",
            "\(bundleID).plist".lowercased(),
            ".ds_store",
        ]
        for name in (try? fm.contentsOfDirectory(
            atPath: dir)) ?? [] {
            if !keptTop.contains(name.lowercased()) {
                // Stage 63: empty __private_info /
                // __pasteboards__ omit nothing (above).
                if ["__private_info", "__pasteboards__"]
                    .contains(name.lowercased()),
                   !omittedContentPresent(
                       atPath: (dir as NSString)
                           .appendingPathComponent(name)) {
                    continue
                }
                ignored.append(name)
            }
        }
        let appDir = (dir as NSString)
            .appendingPathComponent(bundleID)
        let keptApp: Set<String> = [
            "documents", "library",
            AppPathSafety.containerMetadataFileName
                .lowercased(),
            AppPathSafety.containerMetadataStandInName
                .lowercased(),
            ".ds_store",
        ]
        for name in (try? fm.contentsOfDirectory(
            atPath: appDir)) ?? []
        where !keptApp.contains(name.lowercased()) {
            ignored.append("\(bundleID)/\(name)")
        }
        let groupsDir = (dir as NSString)
            .appendingPathComponent("___groups___")
        for name in (try? fm.contentsOfDirectory(
            atPath: groupsDir)) ?? [] {
            if name.hasPrefix(".") {
                if name.lowercased() != ".ds_store" {
                    ignored.append("___groups___/\(name)")
                }
            } else if !name.lowercased()
                .hasSuffix(".plist"),
                !isDirectory((groupsDir as NSString)
                    .appendingPathComponent(name)) {
                ignored.append("___groups___/\(name)")
            }
        }
        return Self.foldedUniqueSorted(ignored)
    }

    /// Declared native/WQ scope at a generic import
    /// root, or nil when no scope is declared (no
    /// manifest, or an identity-only WQ marker). Dual
    /// manifests agree whole via readNativeManifest.
    private func declaredScopeManifest(
        in root: String
    ) throws -> AppBackupManifest? {
        let manifestPath = (root as NSString)
            .appendingPathComponent(Self.manifestFileName)
        let wqPath = (root as NSString)
            .appendingPathComponent(Self.wqManifestFileName)
        if isRegularFile(manifestPath) {
            return try readNativeManifest(
                at: URL(fileURLWithPath: root))
        }
        if isRegularFile(wqPath),
           let dict = AppPathSafety.readPlistDictionary(
               atPath: wqPath,
               maxBytes: Self.maxManifestBytes),
           dict["Parts"] != nil {
            return try readNativeManifest(
                at: URL(fileURLWithPath: root))
        }
        return nil
    }

    /// Non-marker entries beside each level of the
    /// wrapper chain from the picked root down to a
    /// nested import root, named by relative path.
    private func siblingIgnoredEntries(
        sourceRoot: String, importRoot: String
    ) -> [String] {
        guard importRoot != sourceRoot,
              importRoot.hasPrefix(sourceRoot + "/")
        else { return [] }
        let chain = String(
            importRoot.dropFirst(sourceRoot.count + 1))
            .split(separator: "/").map(String.init)
        let markers: Set<String> = [
            Self.wqManifestFileName.lowercased(),
            Self.manifestFileName.lowercased(),
            Self.listingFileName.lowercased(),
            AppPathSafety.containerMetadataFileName
                .lowercased(),
            AppPathSafety.containerMetadataStandInName
                .lowercased(),
            ".ds_store",
        ]
        var ignored: [String] = []
        var level = sourceRoot
        var prefix = ""
        for component in chain {
            let names = (try? FileManager.default
                .contentsOfDirectory(atPath: level)) ?? []
            for name in names
            where name.lowercased()
                    != component.lowercased()
                && !markers.contains(name.lowercased()) {
                ignored.append(
                    prefix.isEmpty
                        ? name : prefix + "/" + name)
            }
            prefix = prefix.isEmpty
                ? component : prefix + "/" + component
            level = (level as NSString)
                .appendingPathComponent(component)
        }
        return ignored
    }

    private func detectGenericIgnoredEntries(
        in root: String,
        keptParts: Set<String> = ["Documents", "Library"]
    ) -> [String] {
        var kept: Set<String> = keptParts
        kept.formUnion([
            Self.wqManifestFileName,
            Self.manifestFileName,
            Self.listingFileName,
            AppPathSafety.containerMetadataFileName,
            AppPathSafety.containerMetadataStandInName,
            ".DS_Store"
        ])
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        // Case-folded (stage 50): a case-variant
        // "documents" is the kept part on APFS, not an
        // ignored entry warning.
        return names.filter { name in
            !kept.contains(where: { keptName in
                keptName.lowercased() == name.lowercased()
            })
        }.sorted()
    }

    private func isDirectory(_ path: String) -> Bool {
        if case .success(let st) = PosixStat.lstat(path: path) { return st.isDirectory }
        return false
    }

    private func isRegularFile(_ path: String) -> Bool {
        if case .success(let st) = PosixStat.lstat(path: path) { return st.isRegular }
        return false
    }

    private static func makeTimestampedBackupName(in directory: URL) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let base = formatter.string(from: Date())
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.appendingPathComponent(base).path) {
            return base
        }
        var seq = 2
        while fm.fileExists(atPath: directory.appendingPathComponent("\(base) (\(seq))").path) {
            seq += 1
        }
        return "\(base) (\(seq))"
    }

    private static func parseBackupSequence(_ name: String) -> Int {
        guard name.hasSuffix(")"),
              let range = name.range(of: " (", options: .backwards) else {
            return 1
        }
        let digits = String(name[range.upperBound..<name.index(before: name.endIndex)])
        if let value = Int(digits), value > 0 { return value }
        return 1
    }
}
