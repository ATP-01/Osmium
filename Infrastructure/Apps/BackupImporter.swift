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
        if let targetInstance, targetInstance.bundleID != descriptor.bundleID {
            throw AppEngineError.instanceIsolationViolation(
                expected: targetInstance.bundleID,
                actual: descriptor.bundleID
            )
        }

        let fm = FileManager.default
        let stagingRoot = stagingDirectory.appendingPathComponent("stage-\(UUID().uuidString)", isDirectory: true)
        let dataRoot = stagingRoot.appendingPathComponent("data", isDirectory: true)
        let groupsContainerRoot = stagingRoot.appendingPathComponent("groups", isDirectory: true)
        try fm.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: groupsContainerRoot, withIntermediateDirectories: true)

        var warnings: [String] = []
        if descriptor.hasKeychain {
            warnings.append("Keychain items are not restored; you may need to sign in again.")
        }

        var skippedSymlinks = 0
        var groupRoots: [String: URL] = [:]

        switch descriptor.format {
        case .osmiumNative:
            let srcURL = URL(fileURLWithPath: descriptor.sourcePath)
            let manifest = try loadAndValidateNativeManifest(at: srcURL, expectedBundleID: descriptor.bundleID)
            for part in manifest.parts {
                let srcPart = srcURL.appendingPathComponent(part, isDirectory: true)
                let dstPart = manifest.isGroupBackup ? dataRoot : dataRoot.appendingPathComponent(part, isDirectory: true)
                try SafeTreeOperations.copyDirectoryContents(from: srcPart.path, to: dstPart.path)
            }

        case .appsManagerADBK:
            let srcURL = URL(fileURLWithPath: descriptor.sourcePath)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: srcURL.path, isDirectory: &isDir)
            if isDir.boolValue {
                try stageUnpackedADBK(
                    sourceDir: srcURL,
                    bundleID: descriptor.bundleID,
                    dataRoot: dataRoot,
                    groupsContainerRoot: groupsContainerRoot,
                    groupRoots: &groupRoots
                )
            } else {
                skippedSymlinks += try stageADBKArchive(
                    archiveURL: srcURL,
                    bundleID: descriptor.bundleID,
                    dataRoot: dataRoot,
                    groupsContainerRoot: groupsContainerRoot,
                    groupRoots: &groupRoots,
                    cancellation: cancellation
                )
            }

        case .iconTweakFolder(let timestamp):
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

            for groupID in descriptor.groups {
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

            for groupID in descriptor.groups {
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
                if cleanPath == "Data.tar.gz"
                    || (cleanPath.hasPrefix("Group-") && cleanPath.hasSuffix(".tar.gz")) {
                    return innerTemp.appendingPathComponent(cleanPath).path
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

            for groupID in descriptor.groups {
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
                if last == AppPathSafety.containerMetadataFileName {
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
            let allowedParts = AppPathSafety.backupParts(for: descriptor.bundleID)
            for part in allowedParts {
                let srcPart = (importRoot as NSString).appendingPathComponent(part)
                guard case .success(let st) = PosixStat.lstat(path: srcPart), st.isDirectory else { continue }
                let dstPart = isGroup ? dataRoot.path : dataRoot.appendingPathComponent(part, isDirectory: true).path
                try SafeTreeOperations.copyDirectoryContents(from: srcPart, to: dstPart)
            }

        case .directory:
            let isGroup = AppPathSafety.isGroupID(descriptor.bundleID)
            let importRoot = isGroup
                ? try findGroupImportRoot(in: descriptor.sourcePath)
                : try findAppImportRoot(in: descriptor.sourcePath)
            let allowedParts = AppPathSafety.backupParts(for: descriptor.bundleID)
            for part in allowedParts {
                let srcPart = (importRoot as NSString).appendingPathComponent(part)
                guard case .success(let st) = PosixStat.lstat(path: srcPart), st.isDirectory else { continue }
                let dstPart = isGroup ? dataRoot.path : dataRoot.appendingPathComponent(part, isDirectory: true).path
                try SafeTreeOperations.copyDirectoryContents(from: srcPart, to: dstPart)
            }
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

        return StagedBackupPayload(
            descriptor: descriptor,
            stagingRootURL: stagingRoot,
            dataPartRootURL: dataRoot,
            restoredParts: restoredParts,
            groupStagingRoots: groupRoots,
            partHashes: partHashes,
            partListings: partListings,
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

        do {
            let expectedParts = instance.isGroupContainer
                ? [AppPathSafety.groupBackupPartName]
                : ["Documents", "Library"]

            var copiedParts: [String] = []
            var partHashes: [String: String] = [:]
            var allListings: [String: [String: String]] = [:]
            var observedChanging = false

            for part in expectedParts {
                if cancellation?.isCancelled == true {
                    throw AppEngineError.cancelled
                }
                let srcPath = instance.isGroupContainer
                    ? instance.dataContainerPath
                    : (instance.dataContainerPath as NSString).appendingPathComponent(part)
                guard case .success(let st) = PosixStat.lstat(path: srcPath), st.isDirectory else {
                    continue
                }

                let beforeIdentity = try TreeSignatureEngine.treeMetadataSignature(at: srcPath, includeIdentity: true)
                let beforeShape = try TreeSignatureEngine.treeMetadataSignature(at: srcPath, includeIdentity: false)

                let dstPartURL = stagingURL.appendingPathComponent(part, isDirectory: true)
                try SafeTreeOperations.copyDirectoryContents(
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
                takenWhileChanging: observedChanging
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
            throw error
        }
    }

    public func loadAndValidateNativeManifest(
        at backupURL: URL,
        expectedBundleID: String,
        expectedInstanceID: String? = nil
    ) throws -> AppBackupManifest {
        let jsonURL = backupURL.appendingPathComponent(Self.manifestFileName)
        let wqPlistURL = backupURL.appendingPathComponent(Self.wqManifestFileName)
        let manifest: AppBackupManifest

        if FileManager.default.fileExists(atPath: jsonURL.path) {
            let data = try Data(contentsOf: jsonURL, options: .uncached)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            manifest = try decoder.decode(AppBackupManifest.self, from: data)
        } else if FileManager.default.fileExists(atPath: wqPlistURL.path) {
            manifest = try parseWQBackupPlist(at: wqPlistURL)
        } else {
            throw AppEngineError.backupManifestInvalid("No backup manifest found in \(backupURL.lastPathComponent)")
        }

        guard manifest.complete else {
            throw AppEngineError.backupManifestInvalid("Backup manifest is not marked complete")
        }
        guard manifest.format == 1 else {
            throw AppEngineError.backupManifestInvalid("Unsupported backup manifest format \(manifest.format)")
        }
        guard manifest.bundleID == expectedBundleID else {
            throw AppEngineError.instanceIsolationViolation(expected: expectedBundleID, actual: manifest.bundleID)
        }
        if let expectedInstanceID, let recordedInstance = manifest.instanceID, !recordedInstance.isEmpty {
            guard recordedInstance == expectedInstanceID else {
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
        guard uniqueParts.count == manifest.parts.count,
              uniqueParts.isSubset(of: allowedParts) else {
            throw AppEngineError.backupManifestInvalid("Backup manifest contains invalid or duplicate parts")
        }

        if let hashes = manifest.partHashes {
            guard Set(hashes.keys) == uniqueParts else {
                throw AppEngineError.backupManifestInvalid("Manifest part hashes do not match parts list")
            }
            for (part, expectedHash) in hashes {
                guard !expectedHash.isEmpty else {
                    throw AppEngineError.backupManifestInvalid("Empty hash for part \(part)")
                }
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
        return root
            .appendingPathComponent("\(originPrefix)-\(instance.bundleID)-\(shortHash)", isDirectory: true)
    }

    // MARK: - Format Inspection Helpers

    private func inspectDirectoryBackup(at url: URL) throws -> [ImportedBackupDescriptor] {
        let fm = FileManager.default
        let path = url.path

        // 1. Osmium/WQ Native backup
        if fm.fileExists(atPath: url.appendingPathComponent(Self.manifestFileName).path)
            || fm.fileExists(atPath: url.appendingPathComponent(Self.wqManifestFileName).path) {
            let manifest: AppBackupManifest
            if fm.fileExists(atPath: url.appendingPathComponent(Self.manifestFileName).path) {
                let data = try Data(contentsOf: url.appendingPathComponent(Self.manifestFileName), options: .uncached)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                manifest = try decoder.decode(AppBackupManifest.self, from: data)
            } else {
                manifest = try parseWQBackupPlist(at: url.appendingPathComponent(Self.wqManifestFileName))
            }
            return [ImportedBackupDescriptor(
                format: .osmiumNative,
                sourcePath: path,
                bundleID: manifest.bundleID,
                declaredBundleIDs: [manifest.bundleID],
                displayName: manifest.name ?? manifest.bundleID,
                createdAt: manifest.created,
                parts: manifest.parts,
                defaultMergeSemantics: manifest.purgesMissingPartsByDefault ? .exactRestore : .preserveExtra
            )]
        }

        // 2. IconTweak2 Folder (Info.plist)
        let infoPlistPath = url.appendingPathComponent("Info.plist").path
        if let info = NSDictionary(contentsOfFile: infoPlistPath) as? [String: Any],
           let descriptor = buildIconTweak2Descriptor(
                info: info,
                format: .iconTweak2Folder,
                sourcePath: path,
                keychainData: fm.contents(atPath: url.appendingPathComponent("Keychain.plist").path)
           ) {
            return [descriptor]
        }

        // 3. Unpacked Apps Manager (.adbk folder with Binfo.plist)
        let binfoPath = url.appendingPathComponent("Binfo.plist").path
        if let binfo = NSDictionary(contentsOfFile: binfoPath) as? [String: Any],
           let bundleID = binfo["id"] as? String,
           AppPathSafety.isValidBundleID(bundleID) {
            let groupsDir = url.appendingPathComponent("___groups___")
            let groupEntries = (try? fm.contentsOfDirectory(atPath: groupsDir.path)) ?? []
            var groups: [String] = []
            var prefMappings: [String: String] = [:]
            if fm.fileExists(atPath: url.appendingPathComponent("\(bundleID).plist").path) {
                prefMappings["\(bundleID).plist"] = "Library/Preferences/\(bundleID).plist"
            }
            for item in groupEntries.sorted() where !item.hasPrefix(".") {
                if item.hasSuffix(".plist") {
                    let gid = String(item.dropLast(".plist".count))
                    prefMappings["___groups___/\(item)"] = "groups/\(gid)/Library/Preferences/\(item)"
                } else {
                    var isSubDir: ObjCBool = false
                    if fm.fileExists(atPath: groupsDir.appendingPathComponent(item).path, isDirectory: &isSubDir),
                       isSubDir.boolValue {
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
                hasKeychain: fm.fileExists(atPath: url.appendingPathComponent("__private_info").path),
                parts: detectAvailableParts(in: url.appendingPathComponent(bundleID).path),
                topLevelPreferenceMappings: prefMappings,
                ignoredEntries: detectADBKIgnoredEntries(in: url.path),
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
            return timestamps.map { stamp in
                let groups = children
                    .filter { $0.hasPrefix(stamp) && $0.hasSuffix(".group") }
                    .map { String($0.dropFirst(stamp.count).dropLast(".group".count)) }
                    .filter { !$0.isEmpty }
                    .sorted()
                let keychainData = fm.contents(atPath: url.appendingPathComponent("\(stamp).plist").path)
                return ImportedBackupDescriptor(
                    format: .iconTweakFolder(timestamp: stamp),
                    sourcePath: path,
                    bundleID: bundleID,
                    declaredBundleIDs: [bundleID],
                    displayName: LaunchServicesStoreParser.builtinSystemNames[bundleID] ?? bundleID,
                    createdAt: formatter.date(from: stamp),
                    groups: groups,
                    hasKeychain: hasNonEmptyKeychainPlist(keychainData),
                    parts: ["Documents", "Library"],
                    defaultMergeSemantics: .preserveExtra
                )
            }
        }

        // 5. Generic directory backup containing Documents/Library
        let importRoot = try findAppImportRoot(in: path)
        let declared = try readDeclaredBundles(in: importRoot)
        let bundleID = declared.first ?? url.lastPathComponent
        guard AppPathSafety.isValidBundleID(bundleID) else {
            throw AppEngineError.invalidBundleID(bundleID)
        }
        return [ImportedBackupDescriptor(
            format: .directory,
            sourcePath: path,
            bundleID: bundleID,
            declaredBundleIDs: declared.isEmpty ? [bundleID] : declared,
            displayName: LaunchServicesStoreParser.builtinSystemNames[bundleID] ?? bundleID,
            parts: detectAvailableParts(in: importRoot),
            ignoredEntries: detectGenericIgnoredEntries(in: importRoot),
            defaultMergeSemantics: .preserveExtra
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
            if clean == "__MACOSX" || clean.hasPrefix("__MACOSX/") { continue }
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

        // 1. IconTweak2 Archive (top-level Info.plist)
        if let infoEntry = byPath["Info.plist"],
           let infoData = infoEntry.data,
           let info = (try? PropertyListSerialization.propertyList(from: infoData, format: nil)) as? [String: Any],
           let descriptor = buildIconTweak2Descriptor(
                info: info,
                format: .iconTweak2Archive,
                sourcePath: url.path,
                keychainData: byPath["Keychain.plist"]?.data
           ) {
            return [descriptor]
        }

        // 2. Apps Manager .adbk Archive (top-level Binfo.plist)
        if let binfoEntry = byPath["Binfo.plist"],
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

            let dataPrefix = bundleID + "/"
            for (_, clean) in cleanEntries {
                if clean == "\(bundleID).plist" {
                    prefMappings[clean] = "Library/Preferences/\(clean)"
                    hasLibrary = true
                } else if clean.hasPrefix(dataPrefix) {
                    let rel = String(clean.dropFirst(dataPrefix.count))
                    if rel == "Documents" || rel.hasPrefix("Documents/") { hasDocuments = true }
                    if rel == "Library" || rel.hasPrefix("Library/") { hasLibrary = true }
                } else if clean.hasPrefix(Self.appsManagerGroupsPrefix) {
                    let rest = String(clean.dropFirst(Self.appsManagerGroupsPrefix.count))
                    let firstPart = String(rest.prefix { $0 != "/" })
                    if !rest.contains("/") && firstPart.hasSuffix(".plist") {
                        let gid = String(firstPart.dropLast(".plist".count))
                        prefMappings[clean] = "groups/\(gid)/Library/Preferences/\(firstPart)"
                        if !gid.isEmpty && !groups.contains(gid) { groups.append(gid) }
                    } else if !firstPart.isEmpty && !firstPart.hasSuffix(".plist") && !groups.contains(firstPart) {
                        groups.append(firstPart)
                    }
                } else if clean == "__private_info" || clean == "__pasteboards__" {
                    ignored.append(clean)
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
                hasKeychain: byPath["__private_info"] != nil,
                parts: parts,
                topLevelPreferenceMappings: prefMappings,
                ignoredEntries: ignored.sorted(),
                defaultMergeSemantics: .preserveExtra
            )]
        }

        // 3. Generic ZIP containing Documents/ and/or Library/ (or App Group backup)
        var declaredBundles: [String] = []
        for (_, clean) in cleanEntries {
            let last = (clean as NSString).lastPathComponent
            if last == Self.wqManifestFileName, let data = byPath[clean]?.data,
               let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
               let bid = dict["BundleID"] as? String {
                guard AppPathSafety.isValidBundleID(bid) else { throw AppEngineError.invalidBundleID(bid) }
                if !declaredBundles.contains(bid) { declaredBundles.append(bid) }
            }
            if (last == AppPathSafety.containerMetadataFileName || last == AppPathSafety.containerMetadataStandInName),
               let data = byPath[clean]?.data,
               let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
               let bid = dict["MCMMetadataIdentifier"] as? String {
                guard AppPathSafety.isValidBundleID(bid) else { throw AppEngineError.invalidBundleID(bid) }
                if !declaredBundles.contains(bid) { declaredBundles.append(bid) }
            }
        }

        var parts = Set<String>()
        for (_, clean) in cleanEntries {
            let comps = clean.split(separator: "/").map(String.init)
            if comps.contains("Documents") { parts.insert("Documents") }
            if comps.contains("Library") { parts.insert("Library") }
            if comps.contains("Group") && byPath.keys.contains(where: { $0.hasSuffix(Self.wqManifestFileName) }) {
                parts.insert("Group")
            }
        }
        guard !parts.isEmpty else {
            throw AppEngineError.unsupportedArchiveFormat("Archive contains no Documents, Library, Info.plist, or Binfo.plist")
        }

        let fallbackID = url.deletingPathExtension().lastPathComponent
        let bundleID = declaredBundles.first ?? fallbackID
        guard AppPathSafety.isValidBundleID(bundleID) else {
            throw AppEngineError.invalidBundleID(bundleID)
        }
        return [ImportedBackupDescriptor(
            format: .genericZip,
            sourcePath: url.path,
            bundleID: bundleID,
            declaredBundleIDs: declaredBundles.isEmpty ? [bundleID] : declaredBundles,
            displayName: LaunchServicesStoreParser.builtinSystemNames[bundleID] ?? bundleID,
            parts: parts.sorted(),
            defaultMergeSemantics: .preserveExtra
        )]
    }

    // MARK: - Staging Helpers

    private func stageADBKArchive(
        archiveURL: URL,
        bundleID: String,
        dataRoot: URL,
        groupsContainerRoot: URL,
        groupRoots: inout [String: URL],
        cancellation: AppCancellationToken?
    ) throws -> Int {
        let dataPrefix = bundleID + "/"
        let prefPrefix = "Library/Preferences/"
        var createdGroups = Set<String>()

        let res = try ArchiveEngine.extractMapped(
            from: archiveURL,
            allowedRootPaths: [dataRoot.path, groupsContainerRoot.path],
            maxTotalBytes: maxArchiveExtractBytes,
            cancellation: cancellation
        ) { clean in
            // Top-level <bundleID>.plist -> Library/Preferences/<bundleID>.plist
            if clean == "\(bundleID).plist" {
                return dataRoot.appendingPathComponent(prefPrefix + clean).path
            }
            // <bundleID>/<rel> -> data/<rel>
            if clean.hasPrefix(dataPrefix) {
                let rel = String(clean.dropFirst(dataPrefix.count))
                guard !rel.isEmpty, !Self.isExcludedImportRelativePath(rel) else { return nil }
                return dataRoot.appendingPathComponent(rel).path
            }
            // ___groups___/<groupID>.plist or ___groups___/<groupID>/<rel>
            if clean.hasPrefix(Self.appsManagerGroupsPrefix) {
                let rest = String(clean.dropFirst(Self.appsManagerGroupsPrefix.count))
                guard !rest.isEmpty else { return nil }
                if !rest.contains("/") && rest.hasSuffix(".plist") {
                    let groupID = String(rest.dropLast(".plist".count))
                    guard AppPathSafety.isValidBundleID(groupID) else { return nil }
                    createdGroups.insert(groupID)
                    return groupsContainerRoot
                        .appendingPathComponent(groupID, isDirectory: true)
                        .appendingPathComponent(prefPrefix + rest)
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
                createdGroups.insert(groupID)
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
        return res.skippedSymlinks
    }

    private func stageUnpackedADBK(
        sourceDir: URL,
        bundleID: String,
        dataRoot: URL,
        groupsContainerRoot: URL,
        groupRoots: inout [String: URL]
    ) throws {
        let fm = FileManager.default
        let appDataSrc = sourceDir.appendingPathComponent(bundleID, isDirectory: true)
        if fm.fileExists(atPath: appDataSrc.path) {
            try copyFilteredImportTree(from: appDataSrc.path, to: dataRoot.path)
        }
        let topPref = sourceDir.appendingPathComponent("\(bundleID).plist")
        if fm.fileExists(atPath: topPref.path) {
            let prefDst = dataRoot.appendingPathComponent("Library/Preferences/\(bundleID).plist")
            try fm.createDirectory(at: prefDst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contentsOf: topPref).write(to: prefDst, options: .atomic)
        }

        let groupsSrc = sourceDir.appendingPathComponent("___groups___", isDirectory: true)
        if let items = try? fm.contentsOfDirectory(atPath: groupsSrc.path) {
            for item in items.sorted() where !item.hasPrefix(".") {
                if item.hasSuffix(".plist") {
                    let gid = String(item.dropLast(".plist".count))
                    guard AppPathSafety.isValidBundleID(gid) else { continue }
                    let gDir = groupsContainerRoot.appendingPathComponent(gid, isDirectory: true)
                    let prefDst = gDir.appendingPathComponent("Library/Preferences/\(item)")
                    try fm.createDirectory(at: prefDst.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(contentsOf: groupsSrc.appendingPathComponent(item)).write(to: prefDst, options: .atomic)
                    groupRoots[gid] = gDir
                } else {
                    let gSrc = groupsSrc.appendingPathComponent(item, isDirectory: true)
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: gSrc.path, isDirectory: &isDir), isDir.boolValue,
                       AppPathSafety.isValidBundleID(item) {
                        let gDir = groupsContainerRoot.appendingPathComponent(item, isDirectory: true)
                        try copyFilteredImportTree(from: gSrc.path, to: gDir.path)
                        groupRoots[item] = gDir
                    }
                }
            }
        }
    }

    private func extractContainerArchive(
        archiveURL: URL,
        into destinationRoot: URL,
        cancellation: AppCancellationToken?
    ) throws -> (extractedFiles: Int, skippedSymlinks: Int) {
        try ArchiveEngine.extractMapped(
            from: archiveURL,
            allowedRootPaths: [destinationRoot.path],
            maxTotalBytes: maxArchiveExtractBytes,
            cancellation: cancellation
        ) { clean in
            guard !Self.isExcludedImportRelativePath(clean) else { return nil }
            return destinationRoot.appendingPathComponent(clean).path
        }
    }

    private func copyFilteredImportTree(from srcPath: String, to dstPath: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: dstPath, withIntermediateDirectories: true)
        let rels = try TreeSignatureEngine.sortedRelativePaths(at: srcPath)
        for rel in rels {
            guard !Self.isExcludedImportRelativePath(rel) else { continue }
            let src = (srcPath as NSString).appendingPathComponent(rel)
            let dst = (dstPath as NSString).appendingPathComponent(rel)
            guard case .success(let st) = PosixStat.lstat(path: src) else { continue }
            if st.isDirectory {
                try fm.createDirectory(atPath: dst, withIntermediateDirectories: true)
            } else if st.isRegular {
                try fm.createDirectory(atPath: (dst as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try Data(contentsOf: URL(fileURLWithPath: src)).write(to: URL(fileURLWithPath: dst), options: .atomic)
            }
        }
    }

    public static func isExcludedImportRelativePath(_ relative: String) -> Bool {
        let first = relative.split(separator: "/").first.map(String.init) ?? relative
        if excludedImportTopLevel.contains(first) { return true }
        return excludedImportPrefixes.contains { relative == $0 || relative.hasPrefix($0 + "/") }
    }

    // MARK: - Root Discovery & Validation Helpers (WQAppsSupport.h)

    private func findAppImportRoot(in dir: String) throws -> String {
        let fm = FileManager.default
        var level = [dir]
        for _ in 0...3 where !level.isEmpty {
            var found: [String] = []
            var next: [String] = []
            for candidate in level {
                if isGroupBackupDirectory(candidate) { continue }
                let hasDocs = isDirectory((candidate as NSString).appendingPathComponent("Documents"))
                let hasLib = isDirectory((candidate as NSString).appendingPathComponent("Library"))
                if hasDocs || hasLib {
                    found.append(candidate)
                    continue
                }
                let children = ((try? fm.contentsOfDirectory(atPath: candidate)) ?? []).sorted()
                for name in children where !name.hasPrefix(".") && name != "__MACOSX" {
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
        var level = [dir]
        for _ in 0...3 where !level.isEmpty {
            var found: [String] = []
            var next: [String] = []
            for candidate in level {
                if isGroupBackupDirectory(candidate) {
                    found.append(candidate)
                    continue
                }
                let children = ((try? fm.contentsOfDirectory(atPath: candidate)) ?? []).sorted()
                for name in children where !name.hasPrefix(".") && name != "__MACOSX" {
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
        throw AppEngineError.missingBackupParts("No App Group backup found inside source.")
    }

    private func isGroupBackupDirectory(_ dir: String) -> Bool {
        let hasGroupDir = isDirectory((dir as NSString).appendingPathComponent(AppPathSafety.groupBackupPartName))
        let hasManifest = isRegularFile((dir as NSString).appendingPathComponent(Self.wqManifestFileName))
            || isRegularFile((dir as NSString).appendingPathComponent(Self.manifestFileName))
        return hasGroupDir && hasManifest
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
            guard isRegularFile(filePath),
                  let plist = NSDictionary(contentsOfFile: filePath) as? [String: Any],
                  let value = plist[key] as? String else {
                continue
            }
            guard AppPathSafety.isValidBundleID(value) else {
                throw AppEngineError.invalidBundleID(value)
            }
            if !ids.contains(value) { ids.append(value) }
        }
        return ids
    }

    private func buildIconTweak2Descriptor(
        info: [String: Any],
        format: BackupSourceFormat,
        sourcePath: String,
        keychainData: Data?
    ) -> ImportedBackupDescriptor? {
        guard let bundleID = info["id"] as? String, AppPathSafety.isValidBundleID(bundleID) else { return nil }
        let version = (info["version"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let hasKeychain = (info["keychain"] as? Bool == true) && hasNonEmptyKeychainPlist(keychainData)
        return ImportedBackupDescriptor(
            format: format,
            sourcePath: sourcePath,
            bundleID: bundleID,
            declaredBundleIDs: [bundleID],
            displayName: (info["displayName"] as? String) ?? bundleID,
            createdAt: info["date"] as? Date,
            version: version,
            groups: info["groups"] as? [String] ?? [],
            hasKeychain: hasKeychain,
            parts: ["Documents", "Library"],
            defaultMergeSemantics: .preserveExtra
        )
    }

    private func hasNonEmptyKeychainPlist(_ data: Data?) -> Bool {
        guard let data,
              let array = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [Any] else {
            return false
        }
        return !array.isEmpty
    }

    private func parseWQBackupPlist(at url: URL) throws -> AppBackupManifest {
        guard let dict = NSDictionary(contentsOfFile: url.path) as? [String: Any] else {
            throw AppEngineError.backupManifestInvalid("Unable to decode .wqbackup.plist")
        }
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
            takenWhileChanging: (dict["TakenWhileChanging"] as? Bool) ?? false
        )
    }

    private func detectAvailableParts(in root: String) -> [String] {
        var parts: [String] = []
        if isDirectory((root as NSString).appendingPathComponent("Documents")) { parts.append("Documents") }
        if isDirectory((root as NSString).appendingPathComponent("Library")) { parts.append("Library") }
        return parts
    }

    private func detectADBKIgnoredEntries(in dir: String) -> [String] {
        let fm = FileManager.default
        return ["__private_info", "__pasteboards__"].filter {
            fm.fileExists(atPath: (dir as NSString).appendingPathComponent($0))
        }
    }

    private func detectGenericIgnoredEntries(in root: String) -> [String] {
        let kept: Set<String> = [
            "Documents",
            "Library",
            Self.wqManifestFileName,
            Self.manifestFileName,
            AppPathSafety.containerMetadataFileName,
            AppPathSafety.containerMetadataStandInName,
            ".DS_Store"
        ]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        return names.filter { !kept.contains($0) }.sorted()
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
