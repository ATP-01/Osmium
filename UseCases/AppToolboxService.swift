import Darwin
import Foundation

// MARK: - Authorized Session

/// Engines composed from a single authorized grant. Only ever produced by `AppToolboxService`
/// after an `AppRootAccessProvider` returned a grant, never from a filesystem existence probe.
public struct AppAuthorizedSession: Sendable {
    public let grant: AppAuthorizedRootGrant
    public let resolver: InstanceResolver
    public let catalog: AppCatalog
    public let cacheScanner: CacheScanner
    public let restorePlanner: RestorePlanner

    public init(
        grant: AppAuthorizedRootGrant,
        resolver: InstanceResolver,
        catalog: AppCatalog,
        cacheScanner: CacheScanner,
        restorePlanner: RestorePlanner
    ) {
        self.grant = grant
        self.resolver = resolver
        self.catalog = catalog
        self.cacheScanner = cacheScanner
        self.restorePlanner = restorePlanner
    }
}

// MARK: - Value Types

public struct AppBackupRecord: Sendable, Hashable, Identifiable {
    public let id: String
    public let url: URL
    public let name: String
    public let manifest: AppBackupManifest
    public let allocatedBytes: UInt64

    public init(id: String, url: URL, name: String, manifest: AppBackupManifest, allocatedBytes: UInt64) {
        self.id = id
        self.url = url
        self.name = name
        self.manifest = manifest
        self.allocatedBytes = allocatedBytes
    }
}

public struct AppInstanceBackupState: Sendable, Hashable {
    public let instanceID: String
    public let directoryURL: URL
    public let records: [AppBackupRecord]

    public init(instanceID: String, directoryURL: URL, records: [AppBackupRecord]) {
        self.instanceID = instanceID
        self.directoryURL = directoryURL
        self.records = records
    }

    public var hasBackup: Bool { !records.isEmpty }
}

public struct AppBackupCreationReceipt: Sendable, Hashable {
    public let instanceID: String
    public let backupURL: URL
    public let manifest: AppBackupManifest
    public let versionID: UUID?
    public let rereadManifestValid: Bool

    public init(
        instanceID: String,
        backupURL: URL,
        manifest: AppBackupManifest,
        versionID: UUID?,
        rereadManifestValid: Bool
    ) {
        self.instanceID = instanceID
        self.backupURL = backupURL
        self.manifest = manifest
        self.versionID = versionID
        self.rereadManifestValid = rereadManifestValid
    }
}

public struct AppStagedImportReceipt: Sendable, Hashable {
    public let descriptor: ImportedBackupDescriptor
    public let staged: StagedBackupPayload
    public let verifiedPartCount: Int

    public init(descriptor: ImportedBackupDescriptor, staged: StagedBackupPayload, verifiedPartCount: Int) {
        self.descriptor = descriptor
        self.staged = staged
        self.verifiedPartCount = verifiedPartCount
    }
}

public struct AppExportArchiveReceipt: Sendable, Hashable {
    public let archiveURL: URL
    public let entryCount: Int
    public let archiveBytes: Int64
    public let verifiedByReread: Bool

    public init(archiveURL: URL, entryCount: Int, archiveBytes: Int64, verifiedByReread: Bool) {
        self.archiveURL = archiveURL
        self.entryCount = entryCount
        self.archiveBytes = archiveBytes
        self.verifiedByReread = verifiedByReread
    }
}

public struct AppRestorePlanRequest: Sendable, Hashable {
    public let backupURL: URL
    public let descriptorIndex: Int
    public let target: AppInstance
    public let mergeSemantics: BackupMergeSemantics?
    public let includeGroups: [String]?
    public let keepSafetyBackupAfterSuccess: Bool
    public let tolerateChangingSource: Bool
    public let computeDiff: Bool

    public init(
        backupURL: URL,
        descriptorIndex: Int = 0,
        target: AppInstance,
        mergeSemantics: BackupMergeSemantics? = nil,
        includeGroups: [String]? = nil,
        keepSafetyBackupAfterSuccess: Bool = true,
        tolerateChangingSource: Bool = false,
        computeDiff: Bool = true
    ) {
        self.backupURL = backupURL
        self.descriptorIndex = descriptorIndex
        self.target = target
        self.mergeSemantics = mergeSemantics
        self.includeGroups = includeGroups
        self.keepSafetyBackupAfterSuccess = keepSafetyBackupAfterSuccess
        self.tolerateChangingSource = tolerateChangingSource
        self.computeDiff = computeDiff
    }
}

public struct AppRestoreExecutionReceipt: Sendable, Hashable {
    public let result: AppRestoreExecutionResult
    public let verifiedParts: [String]
    public let mismatchedParts: [String]
    public let verifiedGroups: [String]
    public let mismatchedGroups: [String]
    public let postRestoreIdentityVerified: Bool
    public let rereadComplete: Bool

    public init(
        result: AppRestoreExecutionResult,
        verifiedParts: [String],
        mismatchedParts: [String] = [],
        verifiedGroups: [String] = [],
        mismatchedGroups: [String] = [],
        postRestoreIdentityVerified: Bool,
        rereadComplete: Bool
    ) {
        self.result = result
        self.verifiedParts = verifiedParts
        self.mismatchedParts = mismatchedParts
        self.verifiedGroups = verifiedGroups
        self.mismatchedGroups = mismatchedGroups
        self.postRestoreIdentityVerified = postRestoreIdentityVerified
        self.rereadComplete = rereadComplete
    }

    /// `true` only when no rollback happened, the journal was cleared, the target identity was
    /// re-verified, and an independent reread confirmed every restored part and group digest
    /// with no mismatch. Stage 48: warnings are part of the verdict itself — the Toolbox UI
    /// checked them separately (stage 47) but the intent path trusted this flag alone, so a
    /// Shortcuts restore with post-commit/keychain/omission warnings reported verified.
    public var isFullyVerified: Bool {
        !result.rolledBack
            && result.droppedGroups.isEmpty
            && result.warnings.isEmpty
            && result.journalCleared
            && rereadComplete
            && postRestoreIdentityVerified
            && mismatchedParts.isEmpty
            && Set(verifiedParts) == Set(result.restoredParts)
            && mismatchedGroups.isEmpty
            && Set(verifiedGroups) == Set(result.restoredGroups)
    }
}

public struct AppCacheScanRequest: Sendable, Hashable {
    public let customTargets: [CacheCustomTarget]
    public let includeCrashLogs: Bool
    public let exclusions: CacheExclusionPolicy
    public let minimumDisplayBytes: UInt64
    /// Post-clean rescan scope: only these instances are walked
    /// again; deselected containers keep their scanned sizes
    /// instead of being re-measured for nothing.
    public let onlyInstanceIDs: Set<String>?

    public init(
        customTargets: [CacheCustomTarget] = [],
        includeCrashLogs: Bool = false,
        exclusions: CacheExclusionPolicy = CacheExclusionPolicy(),
        minimumDisplayBytes: UInt64 = 0,
        onlyInstanceIDs: Set<String>? = nil
    ) {
        self.customTargets = customTargets
        self.includeCrashLogs = includeCrashLogs
        self.exclusions = exclusions
        self.minimumDisplayBytes = minimumDisplayBytes
        self.onlyInstanceIDs = onlyInstanceIDs
    }
}

public struct AppCacheScanOutcome: Sendable, Hashable {
    public let report: CacheScanReport
    public let instances: [AppInstance]

    public init(report: CacheScanReport, instances: [AppInstance]) {
        self.report = report
        self.instances = instances
    }
}

public struct AppCacheCleanRequest: Sendable, Hashable {
    public let entries: [CacheScanEntry]
    public let exclusions: CacheExclusionPolicy
    public let customTargets: [CacheCustomTarget]
    /// Scan start time; items modified after it are kept.
    public let scannedAt: Date?

    public init(
        entries: [CacheScanEntry],
        exclusions: CacheExclusionPolicy = CacheExclusionPolicy(),
        customTargets: [CacheCustomTarget] = [],
        scannedAt: Date? = nil
    ) {
        self.entries = entries
        self.exclusions = exclusions
        self.customTargets = customTargets
        self.scannedAt = scannedAt
    }
}

public struct AppCacheCleanOutcome: Sendable, Hashable {
    public let result: CacheCleanResult
    public let rescan: CacheScanReport
    /// The post-clean rescan itself threw (dead lease, resolver
    /// failure): `result` is still the real clean outcome, but
    /// nothing was re-measured, so no caller may claim the
    /// rescan confirmed the clean.
    public let rescanFailed: Bool

    public init(
        result: CacheCleanResult, rescan: CacheScanReport,
        rescanFailed: Bool = false
    ) {
        self.result = result
        self.rescan = rescan
        self.rescanFailed = rescanFailed
    }

    /// `true` only when nothing was cancelled, the engine
    /// reported no failures or skipped entries, and the rescan
    /// actually ran to completion (not cancelled, not failed,
    /// not partial: a rescan that stopped early or left limited
    /// containers unchecked confirms nothing about them, stage
    /// 26 — same rule the scan cache and intent verdicts use).
    public var isFullyCleaned: Bool {
        !result.cancelled
            && !rescan.cancelled
            && rescan.completed
            && !rescanFailed
            && result.failures.isEmpty
            && result.skippedExcludedIDs.isEmpty
            && result.skippedInvalidIDs.isEmpty
    }
}

// MARK: - Service

/// Narrow AppContainer-owned composition of the app management engines.
///
/// Reuses the existing `StoragePaths`, `JSONBlobStore`, `JSONVersionStore`, `JSONJournalStore` and
/// `TaskCoordinator` adapters. Private-container operations require an `AppRootAccessProvider`; without
/// one the service reports `notConfigured` and refuses every container read or mutation.
public final class AppToolboxService: Sendable {
    public let paths: StoragePaths
    public let backupRootURL: URL
    public let stagingRootURL: URL
    public let exportRootURL: URL

    private let rootAccessProvider: (any AppRootAccessProvider)?
    private let importer: BackupImporter
    private let journalStore: FileAppRestoreJournalStore
    private let versionLedger: VersionStoreAppLedgerAdapter
    private let assetLock: TaskCoordinatorAssetLockAdapter
    private let catalogStorageURL: URL
    private let analyzer = UsageAnalyzer()

    public init(
        paths: StoragePaths,
        blobStore: any BlobStoreProtocol,
        versionStore: any VersionStoreProtocol,
        journalStore: any JournalStoreProtocol,
        coordinator: TaskCoordinator,
        rootAccessProvider: (any AppRootAccessProvider)? = nil
    ) {
        self.paths = paths
        self.rootAccessProvider = rootAccessProvider
        self.backupRootURL = paths.rootDirectory
            .appendingPathComponent("AppBackups", isDirectory: true)
        self.stagingRootURL = paths.rootDirectory
            .appendingPathComponent("AppImportStaging", isDirectory: true)
        self.exportRootURL = paths.rootDirectory
            .appendingPathComponent("AppExports", isDirectory: true)
        self.catalogStorageURL = paths.stateDirectory
            .appendingPathComponent("app-catalog.plist", isDirectory: false)
        self.importer = BackupImporter()
        self.journalStore = FileAppRestoreJournalStore(
            storagePaths: paths,
            writeJournalStore: journalStore
        )
        self.versionLedger = VersionStoreAppLedgerAdapter(
            versionStore: versionStore,
            blobStore: blobStore
        )
        self.assetLock = TaskCoordinatorAssetLockAdapter(coordinator: coordinator)
    }

    public var hasRootAccessProvider: Bool { rootAccessProvider != nil }

    public func requireRootAccessProvider() throws {
        guard rootAccessProvider != nil else {
            throw AppRootAccessError.authorizationRequired
        }
    }

    // MARK: - Authorized Session

    /// Acquires the real container roots and composes the engines that need them.
    public func makeAuthorizedSession() async throws -> AppAuthorizedSession {
        try requireRootAccessProvider()
        guard let rootAccessProvider else {
            throw AppRootAccessError.authorizationRequired
        }

        let grant = try await rootAccessProvider.acquireAppRoots()
        if Task.isCancelled {
            await rootAccessProvider.releaseAppRoots(grant)
            throw CancellationError()
        }
        let resolver = InstanceResolver(roots: grant.roots, access: grant.access)
        let catalog = AppCatalog(
            resolver: resolver,
            storageURL: catalogStorageURL,
            backupRootURL: backupRootURL,
            deviceID: grant.roots.deviceID
        )
        let cacheScanner = CacheScanner(
            resolver: resolver,
            protectedSystemPrefixes: grant.protectedSystemPrefixes
        )
        let restorePlanner = RestorePlanner(
            resolver: resolver,
            importer: importer,
            journalStore: journalStore,
            backupRootURL: backupRootURL,
            stagingParentURL: stagingRootURL,
            versionLedger: versionLedger,
            assetLock: assetLock
        )
        return AppAuthorizedSession(
            grant: grant,
            resolver: resolver,
            catalog: catalog,
            cacheScanner: cacheScanner,
            restorePlanner: restorePlanner
        )
    }

    public func releaseSession(_ session: AppAuthorizedSession) async {
        await rootAccessProvider?.releaseAppRoots(session.grant)
    }

    /// Acquires a grant, runs `body`, and always releases the grant — even when `body` throws.
    public func withAuthorizedSession<T>(
        _ body: @escaping @Sendable (AppAuthorizedSession) async throws -> T
    ) async throws -> T where T: Sendable {
        let session = try await makeAuthorizedSession()
        do {
            let value = try await body(session)
            await releaseSession(session)
            return value
        } catch {
            await releaseSession(session)
            throw error
        }
    }

    // MARK: - Catalog (authorized)

    public func loadCatalog(
        session: AppAuthorizedSession,
        discover: Bool = true,
        measureSizes: Bool = false,
        includeExtensions: Bool = false,
        includeGroups: Bool = false,
        force: Bool = false,
        cancellation: AppCancellationToken? = nil
    ) async throws -> AppCatalogSnapshot {
        try await session.catalog.snapshot(
            discover: discover,
            measureSizes: measureSizes,
            includeExtensions: includeExtensions,
            includeGroups: includeGroups,
            force: force,
            cancellation: cancellation
        )
    }

    /// Re-validates path, symlink ancestry, (dev, ino) identity and on-disk identifier for one instance.
    public func revalidateInstance(
        session: AppAuthorizedSession,
        instance: AppInstance
    ) throws -> ContainerFileIdentity {
        try session.resolver.validateInstance(instance)
    }

    /// Measures one container tree with hard-link deduplication (no symlink traversal).
    public func analyzeContainer(
        path: String,
        cancellation: AppCancellationToken? = nil
    ) throws -> UsageAnalysisReport {
        try analyzer.analyze(rootPath: path, cancellation: cancellation)
    }

    // MARK: - Backups (authorized write)

    public func backupHistory(
        session: AppAuthorizedSession,
        instance: AppInstance
    ) throws -> AppInstanceBackupState {
        try backupHistory(instance: instance)
    }

    /// Sandbox-only history read: backup records live in the app's
    /// own backup root, so listing them must never acquire the
    /// privileged app roots (an acquire per target selection also
    /// churns/evicts the ancestor grant cache for nothing).
    public func backupHistory(
        instance: AppInstance,
        cancellation: AppCancellationToken? = nil
    ) throws -> AppInstanceBackupState {
        let directory = BackupImporter.isolatedBackupDirectory(root: backupRootURL, instance: instance)
        let fm = FileManager.default
        let names: [String]
        do {
            names = try fm.contentsOfDirectory(atPath: directory.path)
        } catch {
            // Stage 40: only a proven-missing directory is an
            // empty history. A refused listing read as "no
            // backups" — the same fake-empty shape the catalog
            // completeness rules exist to prevent.
            let nsError = error as NSError
            let posixCode = (nsError.userInfo[
                NSUnderlyingErrorKey] as? NSError)?.code
            guard posixCode == Int(ENOENT)
                    || posixCode == Int(ENOTDIR)
            else { throw error }
            return AppInstanceBackupState(instanceID: instance.id, directoryURL: directory, records: [])
        }

        var records: [AppBackupRecord] = []
        for name in names.sorted() where !name.hasPrefix(".") {
            if cancellation?.isCancelled == true {
                throw AppEngineError.cancelled
            }
            let url = directory.appendingPathComponent(name, isDirectory: true)
            guard let manifest = try? importer.loadAndValidateNativeManifest(
                at: url,
                expectedBundleID: instance.bundleID,
                expectedInstanceID: instance.id
            ) else {
                continue
            }
            var seen = Set<FileIdentityKey>()
            let measured = HardLinkDeduplicatingWalker.measureTree(
                at: url.path, seenIdentities: &seen,
                cancellation: cancellation)
            if measured.cancelled || cancellation?.isCancelled == true {
                throw AppEngineError.cancelled
            }
            records.append(AppBackupRecord(
                id: "\(instance.id)::\(name)",
                url: url,
                name: name,
                manifest: manifest,
                allocatedBytes: measured.allocatedBytes
            ))
        }
        records.sort { $0.manifest.created > $1.manifest.created }
        return AppInstanceBackupState(instanceID: instance.id, directoryURL: directory, records: records)
    }

    /// Creates a verified native backup, then re-reads and re-validates the written manifest before reporting success.
    public func createBackup(
        session: AppAuthorizedSession,
        instance: AppInstance,
        reason: String?,
        note: String?,
        tolerateChangingSource: Bool,
        cancellation: AppCancellationToken? = nil
    ) async throws -> AppBackupCreationReceipt {
        let outcome = try await importer.createNativeBackup(
            for: instance,
            in: backupRootURL,
            resolver: session.resolver,
            reason: reason,
            note: note,
            tolerateChangingSource: tolerateChangingSource,
            versionLedger: versionLedger,
            cancellation: cancellation
        )

        // Stage 44: a reread failure/mismatch told the
        // caller the backup failed while it listed in
        // history (the stage-43 ledger-orphan shape, one
        // layer up). Remove it before throwing.
        let reread: AppBackupManifest
        do {
            reread = try importer.loadAndValidateNativeManifest(
                at: outcome.backupURL,
                expectedBundleID: instance.bundleID,
                expectedInstanceID: instance.id
            )
            guard reread.parts == outcome.manifest.parts,
                  reread.partHashes == outcome.manifest.partHashes,
                  reread.skippedSpecialFiles
                    == outcome.manifest.skippedSpecialFiles
            else {
                throw AppEngineError.backupManifestInvalid(
                    "Reread manifest does not match the created backup at \(outcome.backupURL.lastPathComponent)"
                )
            }
        } catch {
            try? FileManager.default.removeItem(
                at: outcome.backupURL)
            // Removal verified (stage 45, as safety-backup
            // deletion stage 43): a failed remove left the
            // backup listing in history while the caller
            // was told creation failed, with no trace why.
            if FileManager.default.fileExists(
                atPath: outcome.backupURL.path) {
                throw AppEngineError.ioFailed(
                    "Backup reread failed (\(error.localizedDescription)) and the unverified backup could not be removed: \(outcome.backupURL.lastPathComponent)")
            }
            throw error
        }

        return AppBackupCreationReceipt(
            instanceID: instance.id,
            backupURL: outcome.backupURL,
            manifest: reread,
            versionID: outcome.versionRecord?.id,
            rereadManifestValid: true
        )
    }

    // MARK: - Import / Export (offline, no private access)

    public func inspectBackup(at url: URL) throws -> [ImportedBackupDescriptor] {
        try importer.inspectBackup(at: url)
    }

    /// Stages an inspected backup without touching any live container, then re-verifies staged part digests.
    public func stageImport(
        descriptor: ImportedBackupDescriptor,
        targetInstance: AppInstance? = nil,
        cancellation: AppCancellationToken? = nil
    ) throws -> AppStagedImportReceipt {
        let fm = FileManager.default
        try fm.createDirectory(at: stagingRootURL, withIntermediateDirectories: true)
        let staged = try importer.stageBackup(
            descriptor: descriptor,
            into: stagingRootURL,
            targetInstance: targetInstance,
            cancellation: cancellation
        )
        // Stage 43: a re-verification throw below must not
        // orphan the staged tree (callers clean up only the
        // receipt they never received).
        var stageVerified = false
        defer {
            if !stageVerified {
                try? fm.removeItem(at: staged.stagingRootURL)
            }
        }

        // Group backups stage the whole data root as the single `Group` part; app backups stage
        // `Documents` / `Library` as subdirectories. Re-verify against the same path the importer hashed.
        let isGroupTarget = AppPathSafety.isGroupID(descriptor.bundleID)

        var verified = 0
        for part in staged.restoredParts {
            guard let expected = staged.partHashes[part] else { continue }
            let partPath = isGroupTarget
                ? staged.dataPartRootURL.path
                : staged.dataPartRootURL.appendingPathComponent(part, isDirectory: true).path
            let signature = try TreeSignatureEngine.treeContentSignature(
                at: partPath,
                recordListing: false,
                cancellation: cancellation
            )
            guard signature.exists, signature.digest == expected else {
                throw AppEngineError.backupContentHashMismatch(part: part)
            }
            verified += 1
        }
        guard verified == staged.restoredParts.count else {
            throw AppEngineError.backupManifestInvalid("Staged parts could not all be re-verified.")
        }

        stageVerified = true
        return AppStagedImportReceipt(
            descriptor: descriptor,
            staged: staged,
            verifiedPartCount: verified
        )
    }

    public func discardStagedImport(_ receipt: AppStagedImportReceipt) {
        try? FileManager.default.removeItem(at: receipt.staged.stagingRootURL)
    }

    /// Packs a staged (or any) directory into a ZIP/TAR/TAR.GZ archive, then re-reads it to verify entries.
    public func exportArchive(
        from sourceURL: URL,
        format: ArchiveFormatKind,
        suggestedName: String
    ) throws -> AppExportArchiveReceipt {
        let fm = FileManager.default
        try fm.createDirectory(at: exportRootURL, withIntermediateDirectories: true)

        let relativePaths = try TreeSignatureEngine.sortedRelativePaths(at: sourceURL.path)
        var entries: [ArchiveEntry] = []
        entries.reserveCapacity(relativePaths.count)

        for relative in relativePaths {
            let itemPath = (sourceURL.path as NSString).appendingPathComponent(relative)
            // Stage 43: an unstatable entry is not a skipped
            // entry — silently dropping it produced an archive
            // whose reread count verified against the shortened
            // list, a fake-complete export.
            guard case .success(let st) = PosixStat.lstat(path: itemPath) else {
                throw AppEngineError.ioFailed(
                    "Cannot inspect \(relative) for export")
            }
            // Stage 44: an entry the archive cannot carry
            // is not a skipped entry either — dropping it
            // produced a reread-verified archive missing it
            // (the stage-43 lstat shape).
            if st.isUnsupportedSpecial {
                throw AppEngineError.ioFailed(
                    "Cannot export special file \(relative)")
            }
            if st.isDirectory {
                entries.append(ArchiveEntry(
                    rawName: relative + "/",
                    kind: .directory,
                    size: 0,
                    permissions: st.permissions & 0o777
                ))
            } else if st.isRegular {
                // Descriptor read (stage 45): a symlink/FIFO
                // swapped in after the lstat must not be
                // followed into the archive or block export.
                let data = try Self.readRegularFileNoFollow(
                    atPath: itemPath)
                entries.append(ArchiveEntry(
                    rawName: relative,
                    kind: .regularFile,
                    size: UInt64(data.count),
                    permissions: st.permissions & 0o777,
                    data: data
                ))
            } else if st.isSymlink {
                guard let target = AppPathSafety
                    .readSymlinkTarget(path: itemPath)
                else {
                    throw AppEngineError.ioFailed(
                        "Cannot read symlink \(relative) for export")
                }
                entries.append(ArchiveEntry(
                    rawName: relative,
                    kind: .symlink(target: target),
                    size: 0,
                    permissions: st.permissions & 0o777
                ))
            } else {
                throw AppEngineError.ioFailed(
                    "Cannot export \(relative)")
            }
        }

        let payload: Data
        switch format {
        case .zip:
            payload = try ArchiveEngine.createZip(entries: entries)
        case .tar:
            payload = try ArchiveEngine.createTar(entries: entries)
        case .tarGzip:
            payload = try ArchiveEngine.createTarGzip(entries: entries)
        }

        // Stage 51: cleanBackupName is a display-name
        // cleaner and keeps slashes — a suggested name like
        // "../../evil" reached the destination join and
        // wrote the archive outside the export root (the
        // stage-48 isolated-directory shape). The name is
        // one path component, never a path.
        let safeName = (AppPathSafety.cleanBackupName(suggestedName)
            ?? "osmium-export")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
        let ext: String
        switch format {
        case .zip: ext = "zip"
        case .tar: ext = "tar"
        case .tarGzip: ext = "tar.gz"
        }
        let destination = exportRootURL
            .appendingPathComponent("\(safeName)-\(UUID().uuidString.prefix(8)).\(ext)", isDirectory: false)
        _ = try DurableFileWriter.writeAtomically(payload, to: destination)

        let reread: [ArchiveEntry]
        do {
            reread = try ArchiveEngine.readEntries(from: destination)
        } catch {
            // No orphan archive the caller was told failed.
            try? fm.removeItem(at: destination)
            throw error
        }
        guard reread.count == entries.count else {
            try? fm.removeItem(at: destination)
            throw AppEngineError.archiveCorrupted(
                "Exported archive entry count mismatch (\(reread.count) vs \(entries.count))"
            )
        }
        return AppExportArchiveReceipt(
            archiveURL: destination,
            entryCount: reread.count,
            archiveBytes: Int64(payload.count),
            verifiedByReread: true
        )
    }

    private static func readRegularFileNoFollow(
        atPath path: String
    ) throws -> Data {
        let fd = path.withCString {
            Darwin.open(
                $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK
                    | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw AppEngineError.ioFailed(
                "Cannot open \(path) for export")
        }
        defer { Darwin.close(fd) }
        guard case .success(let st) = PosixStat.fstat(fd: fd),
              st.isRegular else {
            throw AppEngineError.ioFailed(
                "Export source is not a regular file: \(path)")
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
                    "Cannot read \(path) for export")
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    // MARK: - Restore (authorized, mutation)

    public func planRestore(
        session: AppAuthorizedSession,
        request: AppRestorePlanRequest,
        cancellation: AppCancellationToken? = nil
    ) async throws -> AppRestorePlan {
        try await session.restorePlanner.planRestore(
            backupURL: request.backupURL,
            descriptorIndex: request.descriptorIndex,
            target: request.target,
            mergeSemantics: request.mergeSemantics,
            includeGroups: request.includeGroups,
            keepSafetyBackupAfterSuccess: request.keepSafetyBackupAfterSuccess,
            tolerateChangingSource: request.tolerateChangingSource,
            computeDiff: request.computeDiff,
            cancellation: cancellation
        )
    }

    /// Executes a previously produced plan and re-reads every restored part before reporting success.
    public func executeRestore(
        session: AppAuthorizedSession,
        plan: AppRestorePlan,
        descriptorIndex: Int = 0,
        taskID: UUID = UUID(),
        cancellation: AppCancellationToken? = nil
    ) async throws -> AppRestoreExecutionReceipt {
        let result = try await session.restorePlanner.executeRestore(
            plan: plan,
            descriptorIndex: descriptorIndex,
            taskID: taskID,
            cancellation: cancellation
        )

        // Stage 44: the engine already committed. An
        // identity/reread throw here reported failure for a
        // restore that happened on disk; report it
        // unverified instead (same rule as the restage
        // failure below).
        let identity: ContainerFileIdentity
        do {
            identity = try session.resolver
                .validateInstance(plan.target)
        } catch {
            return AppRestoreExecutionReceipt(
                result: result,
                verifiedParts: [],
                mismatchedParts: result.restoredParts,
                mismatchedGroups: result.restoredGroups,
                postRestoreIdentityVerified: false,
                rereadComplete: false
            )
        }

        // Independent reread. Re-stage the backup source (read-only, never touches the live container)
        // to obtain the per-item listing the engine recorded, then compare it against what is now on
        // disk. A part is only verified when every backed-up item is present with a matching digest
        // and nothing was unreadable. Under `preserveExtra` live-only extras are expected and allowed;
        // under `replaceParts` / `exactRestore` live-only leftovers mean the purge did not complete.
        var verified: [String] = []
        var mismatched: [String] = []
        var rereadComplete = true

        // The engine already committed; if the reread cannot be produced the restore is reported as
        // unverified rather than failing a change that already happened on disk.
        let restaged: StagedBackupPayload
        do {
            let descriptors = try importer.inspectBackup(at: URL(fileURLWithPath: plan.backupSourcePath))
            guard descriptors.indices.contains(descriptorIndex) else {
                throw AppEngineError.unsupportedArchiveFormat(
                    "Backup descriptor missing at \(plan.backupSourcePath)"
                )
            }
            restaged = try importer.stageBackup(
                descriptor: descriptors[descriptorIndex],
                into: stagingRootURL,
                targetInstance: plan.target,
                cancellation: cancellation
            )
        } catch {
            return AppRestoreExecutionReceipt(
                result: result,
                verifiedParts: [],
                mismatchedParts: result.restoredParts,
                mismatchedGroups: result.restoredGroups,
                postRestoreIdentityVerified: true,
                rereadComplete: false
            )
        }
        defer { try? FileManager.default.removeItem(at: restaged.stagingRootURL) }

        let requiresNoLiveExtras = plan.mergeSemantics != .preserveExtra
        // Derived from the target, never the plan (stage 44,
        // see RestorePlanner): a forged extra entry excused
        // live leftovers from the verified verdict.
        let protectedEntries = plan.target.protectedEntryNames

        for part in result.restoredParts {
            let partPath = plan.target.isGroupContainer
                ? identity.canonicalPath
                : (identity.canonicalPath as NSString).appendingPathComponent(part)
            guard case .success(let st) = PosixStat.lstat(path: partPath), st.isDirectory else {
                rereadComplete = false
                mismatched.append(part)
                continue
            }
            guard let recorded = restaged.partListings[part] else {
                // No recorded listing to compare against: presence alone is not a verified restore.
                mismatched.append(part)
                continue
            }
            let diff: BackupDiffSummary
            do {
                diff = try TreeSignatureEngine
                    .compareBackupListing(
                        recorded,
                        withLiveTree: partPath,
                        cancellation: cancellation
                    )
            } catch {
                // Committed already: unverified, not failed.
                rereadComplete = false
                mismatched.append(part)
                continue
            }
            if !diff.unreadable.isEmpty {
                rereadComplete = false
            }
            let backedUpItemsPresent = diff.added.isEmpty && diff.modified.isEmpty
            // Only live-only *files* count as leftovers. The engine deliberately re-creates the
            // target's standard subdirectories after restoring, and protected entries are preserved
            // on purpose, so neither may be treated as an incomplete purge.
            let unexpectedLiveExtras = diff.removed.filter { relative in
                let topLevel = relative.split(separator: "/").first.map(String.init) ?? relative
                // Case-folded (stage 47): APFS treats
                // "storekit" as the protected StoreKit.
                if protectedEntries.contains(where: {
                    $0.lowercased() == topLevel.lowercased()
                }) { return false }
                let liveItemPath = (partPath as NSString).appendingPathComponent(relative)
                if case .success(let st) = PosixStat.lstat(path: liveItemPath), st.isDirectory {
                    return false
                }
                return true
            }
            let liveExtrasAcceptable = !requiresNoLiveExtras || unexpectedLiveExtras.isEmpty
            if backedUpItemsPresent && liveExtrasAcceptable && diff.unreadable.isEmpty {
                verified.append(part)
            } else {
                mismatched.append(part)
            }
        }

        // Stage 48: restored groups get the same independent
        // reread as parts. Group copy errors throw, but a
        // group whose live tree does not match the staged
        // listing (partial purge, unreadable items) still
        // read verified because only parts were compared.
        var verifiedGroups: [String] = []
        var mismatchedGroups: [String] = []
        for groupID in result.restoredGroups {
            // Path shape was validated at execute (stage 47/48);
            // a group container the restore created has no
            // metadata identifier yet, so re-validating here
            // would fail every created group unverified.
            // Folded (stage 51): restoredGroups carry the
            // on-disk spelling the plan normalized to
            // (stage 40), groupListings key off the
            // descriptor's spelling — an exact lookup read
            // a case-variant group mismatched/unverified
            // after a correct restore.
            guard let groupPath = plan.target.appGroupPaths[groupID],
                  case .success(let st) =
                    PosixStat.lstat(path: groupPath),
                  st.isDirectory,
                  let recorded = restaged.groupListings
                    .first(where: {
                        $0.key.lowercased()
                            == groupID.lowercased()
                    })?.value
            else {
                rereadComplete = false
                mismatchedGroups.append(groupID)
                continue
            }
            let diff: BackupDiffSummary
            do {
                diff = try TreeSignatureEngine
                    .compareBackupListing(
                        recorded,
                        withLiveTree: groupPath,
                        cancellation: cancellation
                    )
            } catch {
                rereadComplete = false
                mismatchedGroups.append(groupID)
                continue
            }
            if !diff.unreadable.isEmpty {
                rereadComplete = false
            }
            // Group restore always replaces (protected
            // metadata aside), so live-only files are
            // leftovers; directories may be standard
            // subdirectories the engine re-created.
            let unexpectedLiveExtras = diff.removed.filter { relative in
                let topLevel = relative.split(separator: "/").first.map(String.init) ?? relative
                if topLevel.lowercased()
                    == AppPathSafety.containerMetadataFileName
                        .lowercased() { return false }
                let liveItemPath = (groupPath as NSString)
                    .appendingPathComponent(relative)
                if case .success(let st) = PosixStat.lstat(path: liveItemPath), st.isDirectory {
                    return false
                }
                return true
            }
            if diff.added.isEmpty && diff.modified.isEmpty
                && unexpectedLiveExtras.isEmpty
                && diff.unreadable.isEmpty {
                verifiedGroups.append(groupID)
            } else {
                mismatchedGroups.append(groupID)
            }
        }

        return AppRestoreExecutionReceipt(
            result: result,
            verifiedParts: verified,
            mismatchedParts: mismatched,
            verifiedGroups: verifiedGroups,
            mismatchedGroups: mismatchedGroups,
            postRestoreIdentityVerified: true,
            rereadComplete: rereadComplete
        )
    }

    public func recoverInterruptedRestore(
        session: AppAuthorizedSession
    ) async throws -> InterruptedRestoreRecoveryResult {
        try await session.restorePlanner.recoverInterruptedRestore()
    }

    public func hasActiveRestoreJournal() async throws -> Bool {
        try await journalStore.loadActiveRestoreJournal() != nil
    }

    // MARK: - Cache (authorized)

    public func scanCaches(
        session: AppAuthorizedSession,
        request: AppCacheScanRequest,
        cancellation: AppCancellationToken? = nil,
        onProgress: CacheProgressCallback? = nil
    ) async throws -> AppCacheScanOutcome {
        // Per-capability routing: each part of the scan uses the
        // strongest access actually granted, and the parts merge.
        // The previous all-or-nothing routing sent the whole scan
        // to the plain-path scanner whenever custom targets were
        // configured or the App Data lease was missing — on device
        // that scanner enumerates 0 containers under a consumed
        // extension, so built-ins, customs and crash logs all
        // vanished together.
        var exclusions = request.exclusions
        exclusions.protectedPathPrefixes.formUnion(
            session.grant.protectedSystemPrefixes)
        let crashLogLease = request.includeCrashLogs
            ? (session.grant.crashLogLeafLease
                ?? session.grant.crashLogLease)
            : nil
        let crashLogIsLeaf = session.grant.crashLogLeafLease != nil
        let deniedNotes = Self.deniedRootNotes(session.grant)
        // Crash logs requested but no lease granted: the FD scan
        // below cannot walk them at all, so the report is
        // incomplete — never completed (a completed report is
        // replayed from the 5-minute cache as if crash logs had
        // been checked and found empty).
        let crashLogsUnscannedNote: String? =
            request.includeCrashLogs && crashLogLease == nil
            ? Self.crashLogUnavailableNote(session.grant)
            : nil

        if let appDataLease = session.grant.appDataLease {
            let enumeration = try await CacheScanner.enumerateInstancesFD(
                appDataLease: appDataLease,
                roots: session.grant.roots,
                displayNames: catalogDisplayNames(
                    deviceID: session.grant.roots.deviceID),
                cancellation: cancellation,
                onProgress: onProgress)
            let instances = request.onlyInstanceIDs.map { only in
                // Case-folded (stage 43): scoped IDs come from
                // an earlier scan whose bundle/path spelling
                // may differ in case from this enumeration.
                let folded = Set(only.map { $0.lowercased() })
                return enumeration.instances.filter {
                    folded.contains($0.id.lowercased())
                }
            } ?? enumeration.instances
            // Stage 51: a scoped rescan that found every
            // container it named is not polluted by other
            // containers' unreadable identities (the
            // stage-34/35 guests rule) — counting them made
            // every scoped clean read partial forever while
            // any identity-unreadable container existed. A
            // scoped container that itself went missing may
            // be one of the unreadable ones, so the
            // remainder counts then.
            let scopedMissingFD = request.onlyInstanceIDs.map {
                only in
                let found = Set(
                    instances.map { $0.id.lowercased() })
                return !only.allSatisfy {
                    found.contains($0.lowercased())
                }
            } ?? false
            // Unknown (.directoryName) containers already
            // produce limited rows on a full scan, so they
            // join the unnamed remainder only when a scoped
            // target went missing — it may be one of them
            // under its UUID identity (audit A2: scoped
            // rescan read completed over a container whose
            // metadata went unreadable). Gate stage 4: an
            // unknown container the scoped rescan itself
            // found already produces its limited row in
            // scanFD below, so only unidentified containers
            // outside the scope join the remainder — the
            // missing target cannot be a container that was
            // found under the ID the scope named, and
            // counting it in both places showed one
            // container as two. Its row still keeps the
            // report incomplete.
            let scopedUnknownFD = CacheScanner
                .deduplicatedInstances(instances)
                .filter {
                    $0.metadataSource == .directoryName
                        && !$0.isGroupContainer
                }.count
            let identityRemainderFD =
                request.onlyInstanceIDs == nil
                ? enumeration.identityUnreadable
                : scopedMissingFD
                    ? enumeration.identityUnreadable
                        + max(
                            0,
                            enumeration.unidentifiedContainers
                                - scopedUnknownFD)
                    : 0
            let identityNoteCountFD =
                request.onlyInstanceIDs == nil || scopedMissingFD
                ? enumeration.identityUnreadable
                    + enumeration.unidentifiedContainers
                : 0
            // Stage 52: the guests remainder follows the same
            // missing-scoped rule. A scoped rescan naming a
            // LiveContainer guest can never find it in the
            // native-only FD enumeration, so suppressing the
            // remainder unconditionally read that rescan
            // completed/empty over a guest nobody checked —
            // the stage-51 identity shape for guests. A
            // missing native ID is not a guest and does not
            // revive the remainder.
            let scopedGuestMissingFD =
                request.onlyInstanceIDs.map { only in
                    let found = Set(
                        instances.map { $0.id.lowercased() })
                    return only.contains {
                        $0.lowercased()
                            .hasPrefix("livecontainer:")
                            && !found.contains($0.lowercased())
                    }
                } ?? false
            var notes: [String] = []
            if identityNoteCountFD > 0,
               scopedUnknownFD > 0
                   || enumeration.identityUnreadable > 0 {
                // One merged explanation (0.3.9): unknown rows
                // already visible as limited entries and
                // containers with no row at all are different
                // sets; naming both counts separately stops
                // "5 limited + 5 unreadable" reading as 10.
                // Rows actually in this report: a scoped
                // rescan lists only its named containers, so
                // the enumeration-wide unidentified count
                // would claim locked rows that are not here.
                notes.append(Self.identityNote(
                    listed: enumeration.listedContainers,
                    unidentifiedRows: scopedUnknownFD,
                    unreadableNoRow: enumeration.identityUnreadable))
            }
            notes += deniedNotes
            // Stage 34: the FD enumeration walks native
            // containers only; a LiveContainer host's guests
            // (which the plain resolver enumerates) went
            // unchecked, so a full scan must not read completed
            // — an intent clean would call a guest-only bundle
            // not-found, or a native+guest bundle fully cleaned,
            // over caches nobody measured. Counted as one
            // unnamed limited container, like identity-
            // unreadable ones, so intent verdicts go partial.
            // A scoped rescan (onlyInstanceIDs) names its
            // containers explicitly and is not polluted —
            // unless it names a guest this enumeration never
            // walks (stage 52, above).
            let guestsUnchecked =
                enumeration.liveContainerGuestsUnchecked
                && (request.onlyInstanceIDs == nil
                    || scopedGuestMissingFD)
            if guestsUnchecked {
                notes.append(NSLocalizedString(
                    "cleaner.note.livecontainer_guests_unchecked",
                    comment: ""))
            }
            if enumeration.cancelled {
                return AppCacheScanOutcome(
                    report: CacheScanReport(
                        entries: [], checkedContainers: 0,
                        limitedContainers: 0, excludedCount: 0,
                        totalReclaimableLogicalBytes: 0,
                        totalReclaimableAllocatedBytes: 0,
                        completed: false, cancelled: true,
                        notes: notes, scannedAt: Date()),
                    instances: instances)
            }
            let scanned = await session.cacheScanner.scanFD(
                appDataLease: appDataLease,
                crashLogLease: crashLogLease,
                crashLogLeaseIsLeaf: crashLogIsLeaf,
                instances: instances,
                exclusions: exclusions,
                minimumDisplayBytes: request.minimumDisplayBytes,
                cancellation: cancellation,
                onProgress: onProgress)
            var customEntries: [CacheScanEntry] = []
            var customLimited = 0
            var customDuplicates = 0
            var customCancelled = false
            var customIncomplete = false
            if !request.customTargets.isEmpty, !scanned.cancelled {
                let custom = await session.cacheScanner
                    .scanCustomTargetsFD(
                        appDataLease: appDataLease,
                        instances: instances,
                        customTargets: request.customTargets,
                        exclusions: exclusions,
                        noteUnmatchedTargets:
                            request.onlyInstanceIDs == nil,
                        cancellation: cancellation,
                        onProgress: onProgress)
                customEntries = custom.entries
                customLimited = custom.limitedCount
                customDuplicates = custom.duplicates
                customCancelled = custom.cancelled
                customIncomplete = custom.incomplete
                notes += custom.notes
            }
            let entries = Self.sortedEntries(
                scanned.entries + customEntries)
            let totals = Self.reclaimableTotals(entries)
            let report = CacheScanReport(
                entries: entries,
                checkedContainers: scanned.checkedContainers,
                // Identity-unreadable containers are limited
                // containers with no entry row: counting them
                // here (stage 23) lets callers tell "limited
                // rows exist" from "containers exist that no
                // row names" — the latter may belong to any
                // bundle, so an intent clean must not call that
                // bundle not-found or fully cleaned.
                limitedContainers: scanned.limitedContainers
                    + customLimited
                    + identityRemainderFD
                    + (guestsUnchecked ? 1 : 0),
                excludedCount: scanned.excludedCount,
                totalReclaimableLogicalBytes: totals.logical,
                totalReclaimableAllocatedBytes: totals.allocated,
                totalHardLinkDuplicatesSkipped:
                    scanned.totalHardLinkDuplicatesSkipped
                    + customDuplicates,
                completed: scanned.completed
                    && customLimited == 0
                    && !customCancelled
                    && !customIncomplete
                    && deniedNotes.isEmpty
                    && crashLogsUnscannedNote == nil
                    && identityRemainderFD == 0
                    && !guestsUnchecked,
                cancelled: scanned.cancelled || customCancelled,
                hasUnscannedScope: scanned.hasUnscannedScope
                    || customIncomplete
                    || !deniedNotes.isEmpty
                    || crashLogsUnscannedNote != nil
                    || identityRemainderFD > 0
                    || guestsUnchecked,
                notes: scanned.notes + notes
                    + (crashLogsUnscannedNote.map { [$0] } ?? []),
                scannedAt: scanned.scannedAt)
            return AppCacheScanOutcome(
                report: report, instances: instances)
        }

        // No App Data lease (fixture grants, or the root was
        // refused): plain-path scan for app/custom entries, but
        // crash logs still go through their FD lease when one was
        // granted instead of a plain path.
        // Resolver walk is the listing stage; without this
        // the UI kept claiming "acquiring authorization"
        // for its whole duration (gate stage 2).
        onProgress?(CacheOperationProgress(
            stage: .listingContainers))
        let resolution = try session.resolver
            .resolveAllInstancesWithDiagnostics(
                includeExtensions: false,
                includeGroups: false,
                cancellation: cancellation
            )
        let instances = request.onlyInstanceIDs.map { only in
            let folded = Set(only.map { $0.lowercased() })
            return resolution.instances.filter {
                folded.contains($0.id.lowercased())
            }
        } ?? resolution.instances
        let scanned = session.cacheScanner.scan(
            instances: instances,
            customTargets: request.customTargets,
            crashLogPaths: crashLogLease == nil && request.includeCrashLogs
                ? session.grant.crashLogPaths : [],
            exclusions: exclusions,
            minimumDisplayBytes: request.minimumDisplayBytes,
            cancellation: cancellation,
            onProgress: onProgress
        )
        var entries = scanned.entries
        // Identity-unreadable containers the resolver omitted
        // are limited containers with no entry row, exactly as
        // on the FD path (stage 23/24): without this the plain
        // scan read completed and an intent clean called a
        // bundle that may live in such a container not-found
        // (or fully cleaned) on no evidence.
        // Stage 51: plain-route mirror of the FD scoped
        // rule above — other containers' unreadable
        // identities do not pollute a scoped rescan that
        // found every container it named.
        let scopedMissingPlain = request.onlyInstanceIDs.map {
            only in
            let found = Set(instances.map { $0.id.lowercased() })
            return !only.allSatisfy {
                found.contains($0.lowercased())
            }
        } ?? false
        // Stage 35: unreadable LiveContainer guests are the
        // plain-route mirror of stage 34's FD guests-unchecked
        // remainder — unnamed limited containers, so a full
        // scan cannot read completed/not-found over them. A
        // scoped rescan names its containers and is not
        // polluted, exactly as on the FD route — unless it
        // names a guest that went missing/unreadable, which
        // may be one of the unreadable guests (stage 52,
        // the stage-51 missing-scoped rule for guests).
        let scopedGuestMissingPlain =
            request.onlyInstanceIDs.map { only in
                let found = Set(
                    instances.map { $0.id.lowercased() })
                return only.contains {
                    $0.lowercased().hasPrefix("livecontainer:")
                        && !found.contains($0.lowercased())
                }
            } ?? false
        let guestsUnreadable =
            request.onlyInstanceIDs == nil
                || scopedGuestMissingPlain
            ? resolution.liveContainerGuestsUnreadable : 0
        let identityRemainderPlain =
            request.onlyInstanceIDs == nil || scopedMissingPlain
            ? resolution.identityUnreadable : 0
        var limitedContainers = scanned.limitedContainers
            + identityRemainderPlain
            + guestsUnreadable
        var completed = scanned.completed
            && identityRemainderPlain == 0
            && guestsUnreadable == 0
        var cancelled = scanned.cancelled
        var identityNotes: [String] = []
        if identityRemainderPlain > 0 {
            identityNotes.append(Self.identityNote(
                listed: resolution.listedApplicationContainers,
                unidentifiedRows: 0,
                unreadableNoRow: identityRemainderPlain))
        }
        if guestsUnreadable > 0 {
            identityNotes.append(NSLocalizedString(
                "cleaner.note.livecontainer_guests_unchecked",
                comment: ""))
        }
        var crashExcludedCount = 0
        if let crashLogLease, !cancelled {
            onProgress?(CacheOperationProgress(
                stage: .scanningCrashLogs))
            let outcome = await CacheScanner.crashLogEntryFD(
                lease: crashLogLease, isLeaf: crashLogIsLeaf,
                exclusions: exclusions,
                cancellation: cancellation)
            if outcome.cancelled { cancelled = true }
            if let crash = outcome.entry {
                entries = Self.sortedEntries(entries + [crash])
                // Excluded crash row = designed skip, as in
                // scanFD: counted excluded, and its
                // limitedness does not poison `completed`.
                if crash.excluded { crashExcludedCount += 1 }
                if crash.limited && !crash.excluded {
                    limitedContainers += 1
                    completed = false
                }
            }
        }
        // Without a lease the plain scanner above still walks
        // crashLogPaths when the grant carries them; only when
        // neither exists were crash logs requested but unscanned.
        let unscannedNote = session.grant.crashLogPaths.isEmpty
            ? crashLogsUnscannedNote : nil
        let totals = Self.reclaimableTotals(entries)
        let report = CacheScanReport(
            entries: entries,
            checkedContainers: scanned.checkedContainers,
            limitedContainers: limitedContainers,
            excludedCount: scanned.excludedCount
                + crashExcludedCount,
            totalReclaimableLogicalBytes: totals.logical,
            totalReclaimableAllocatedBytes: totals.allocated,
            totalHardLinkDuplicatesSkipped:
                scanned.totalHardLinkDuplicatesSkipped,
            // A refused root (deniedNotes) with 0 containers is
            // not a completed scan; caching it as one polluted
            // the 5-minute cache with a fake empty result. Same
            // for crash logs requested but never scanned.
            completed: completed && !cancelled
                && deniedNotes.isEmpty
                && unscannedNote == nil,
            cancelled: cancelled,
            hasUnscannedScope: scanned.hasUnscannedScope
                || identityRemainderPlain > 0
                || guestsUnreadable > 0
                || !deniedNotes.isEmpty
                || unscannedNote != nil,
            notes: scanned.notes + deniedNotes + identityNotes
                + (unscannedNote.map { [$0] } ?? []),
            scannedAt: scanned.scannedAt
        )
        return AppCacheScanOutcome(report: report, instances: instances)
    }

    /// Merged limited/identity explanation. Unknown-identity
    /// containers appear as locked limited rows; containers
    /// whose metadata could not be read at all have no row.
    /// The two counts are named separately so they cannot be
    /// misread as one set counted twice (device 0.3.8: 419
    /// listed, 5 limited, 5 identity-unreadable — the same 5).
    static func identityNote(
        listed: Int, unidentifiedRows: Int, unreadableNoRow: Int
    ) -> String {
        if unreadableNoRow == 0 {
            return String(
                format: NSLocalizedString(
                    "cleaner.note.identity_locked_rows_format",
                    comment: ""),
                Int64(listed), Int64(unidentifiedRows))
        }
        if unidentifiedRows == 0 {
            return String(
                format: NSLocalizedString(
                    "cleaner.note.identity_no_row_format",
                    comment: ""),
                Int64(listed), Int64(unreadableNoRow))
        }
        return String(
            format: NSLocalizedString(
                "cleaner.note.identity_both_format", comment: ""),
            Int64(listed), Int64(unidentifiedRows),
            Int64(unreadableNoRow))
    }

    /// Why crash logs could not be scanned, as a report note:
    /// the grant's own reason when it recorded one.
    private static func crashLogUnavailableNote(
        _ grant: AppAuthorizedRootGrant
    ) -> String {
        guard let reason = grant.crashLogUnavailableReason,
              !reason.isEmpty
        else {
            return NSLocalizedString(
                "cleaner.crash_logs.unavailable", comment: "")
        }
        return String(
            format: NSLocalizedString(
                "cleaner.crash_logs.unavailable_format", comment: ""),
            reason)
    }

    /// Denied roots that affect the Cleaner, named in the report:
    /// an empty section caused by a refused root must not read as
    /// "nothing to clean". App Groups is not walked by the
    /// Cleaner, so its refusal is not scan news.
    private static func deniedRootNotes(
        _ grant: AppAuthorizedRootGrant
    ) -> [String] {
        // Filter by path, not display name: root names are
        // localized presentation and must not carry identity.
        grant.deniedRoots
            .filter { $0.path != grant.roots.appGroupRoot }
            .map { state in
                String(
                    format: NSLocalizedString(
                        "cleaner.note.root_unavailable_format",
                        comment: ""),
                    state.name, state.path,
                    state.reason ?? NSLocalizedString(
                        "cleaner.note.access_denied", comment: ""))
            }
    }

    private static func sortedEntries(
        _ entries: [CacheScanEntry]
    ) -> [CacheScanEntry] {
        entries.sorted {
            if $0.totalAllocatedBytes != $1.totalAllocatedBytes {
                return $0.totalAllocatedBytes > $1.totalAllocatedBytes
            }
            return $0.totalLogicalBytes > $1.totalLogicalBytes
        }
    }

    private static func reclaimableTotals(
        _ entries: [CacheScanEntry]
    ) -> (logical: UInt64, allocated: UInt64) {
        let reclaimable = CacheScanner.withoutCovered(
            entries.filter {
                !$0.excluded && !$0.limited && $0.identityVerified
            })
        return (
            reclaimable.reduce(UInt64(0)) { $0 &+ $1.totalLogicalBytes },
            reclaimable.reduce(UInt64(0)) {
                $0 &+ $1.totalAllocatedBytes
            })
    }

    /// Display names from the persisted app catalog (own sandbox
    /// file), keyed by container path and by bundle ID. The FD
    /// enumeration itself only sees bundle IDs in container
    /// metadata; without this mapping every Cleaner row would be
    /// titled by bundle ID. A missing/stale catalog simply yields
    /// no mapping and the bundle ID stands.
    private func catalogDisplayNames(
        deviceID: String
    ) -> [String: String] {
        // Bounded read (stage 31): the size stat is not a
        // bound — a catalog grown/swapped between stat and
        // read was loaded whole. Read at most cap+1 bytes
        // and reject over-cap, like readCapped.
        guard let handle = try? FileHandle(
                forReadingFrom: catalogStorageURL)
        else { return [:] }
        defer { try? handle.close() }
        guard let data = try? handle.read(
                upToCount: AppCatalog.maxInventoryFileBytes + 1),
              data.count <= AppCatalog.maxInventoryFileBytes,
              let snapshot = try? PropertyListDecoder().decode(
                AppCatalogSnapshot.self, from: data),
              snapshot.schemaVersion == 1,
              snapshot.deviceID == deviceID,
              snapshot.entries.count <= AppCatalog.maxEntries
        else { return [:] }
        var names: [String: String] = [:]
        for entry in snapshot.entries {
            let instance = entry.instance
            // Catalog names are persisted, not freshly
            // sanitized (a LiveContainer guest name reaches the
            // snapshot unsanitized): re-sanitize before it
            // titles a cleaner row (stage 29).
            guard instance.displayName.utf8.count <= 1024,
                  let name = LaunchServicesStoreParser
                      .sanitizeDisplayName(instance.displayName),
                  AppPathSafety.isValidBundleID(instance.bundleID)
            else { continue }
            if names[instance.dataContainerPath] == nil {
                names[instance.dataContainerPath] = name
            }
            let canonical = AppPathSafety.canonicalPath(
                instance.dataContainerPath)
            if names[canonical] == nil {
                names[canonical] = name
            }
            if name != instance.bundleID,
               names[instance.bundleID] == nil {
                names[instance.bundleID] = name
            }
            // Case-folded bundle key too (stage 39): the FD
            // enumeration's metadata spelling can differ in
            // case from the catalog's, and an exact-key lookup
            // titled the row by bundle ID instead of its name.
            let folded = instance.bundleID.lowercased()
            if name != instance.bundleID, names[folded] == nil {
                names[folded] = name
            }
        }
        return names
    }

    /// Progress callback with each snapshot transformed.
    /// `Optional.map` returning a `@Sendable` closure that
    /// captures the wrapped callback does not typecheck
    /// under Swift 6 (gate stage 2, verified with swiftc
    /// 6.4.4 -swift-version 6); this shape does.
    private static func remapProgress(
        _ callback: CacheProgressCallback?,
        _ transform: @escaping @Sendable (
            CacheOperationProgress
        ) -> CacheOperationProgress
    ) -> CacheProgressCallback? {
        guard let callback else { return nil }
        return { callback(transform($0)) }
    }

    /// Cleans the selected entries and immediately rescans; success is only reported from the rescan.
    /// A cancelled clean skips the rescan and returns its result
    /// with a cancelled rescan report: rescanning after cancel
    /// used to throw and discard what was actually deleted.
    public func cleanCaches(
        session: AppAuthorizedSession,
        request: AppCacheCleanRequest,
        rescan: AppCacheScanRequest,
        cancellation: AppCancellationToken? = nil,
        onProgress: CacheProgressCallback? = nil
    ) async throws -> AppCacheCleanOutcome {
        // Two real phases: deleting the selected entries,
        // then the verification rescan. Each phase keeps its
        // own counts; the step label stops the rescan's
        // 0/N reading as the bar going backwards.
        let cleanProgress = Self.remapProgress(onProgress) {
            $0.withStep(index: 1, count: 2)
        }
        // Keep the rescan's real sub-stage counts
        // (identify/measure); step 2/2 labels them as
        // verification in the UI.
        let rescanProgress = Self.remapProgress(onProgress) {
            $0.withStep(index: 2, count: 2)
        }
        var exclusions = request.exclusions
        exclusions.protectedPathPrefixes.formUnion(
            session.grant.protectedSystemPrefixes)
        let crashLogLease = session.grant.crashLogLeafLease
            ?? session.grant.crashLogLease
        let crashLogIsLeaf = session.grant.crashLogLeafLease != nil
        // Always the explicit array, even empty: an empty list
        // means no custom target is still configured, so a target
        // removed after the scan must not delete.
        let activeCustomTargets = request.customTargets
        let result: CacheCleanResult
        if let appDataLease = session.grant.appDataLease {
            result = await session.cacheScanner.cleanFD(
                appDataLease: appDataLease,
                crashLogLease: crashLogLease,
                crashLogLeaseIsLeaf: crashLogIsLeaf,
                entries: request.entries,
                exclusions: exclusions,
                activeCustomTargets: activeCustomTargets,
                cancellation: cancellation,
                scannedAt: request.scannedAt,
                onProgress: cleanProgress)
        } else if let crashLogLease,
                  request.entries.contains(where: {
                      $0.kind == .crashLogs
                  }) {
            // Crash logs clean by descriptor even when the App
            // Data root was refused; the rest uses the plain
            // scanner as before.
            let crashEntries = request.entries.filter {
                $0.kind == .crashLogs
            }
            let otherEntries = request.entries.filter {
                $0.kind != .crashLogs
            }
            // Split clean, one stage: both segments report
            // against the combined total with the second
            // segment offset by the first, or the bar runs
            // 1/1 -> 0/N and deleted bytes reset to zero
            // mid-stage (agy 0.3.9 P1).
            let splitTotal = request.entries.count
            let crashCount = crashEntries.count
            let crashProgress = Self.remapProgress(cleanProgress) {
                progress in
                CacheOperationProgress(
                    stage: progress.stage,
                    stepIndex: progress.stepIndex,
                    stepCount: progress.stepCount,
                    completed: progress.completed.map {
                        min($0, crashCount)
                    },
                    total: splitTotal,
                    currentLabel: progress.currentLabel,
                    bytesSoFar: progress.bytesSoFar)
            }
            let crashResult = await session.cacheScanner.cleanFD(
                appDataLease: nil,
                crashLogLease: crashLogLease,
                crashLogLeaseIsLeaf: crashLogIsLeaf,
                entries: crashEntries,
                exclusions: exclusions,
                activeCustomTargets: activeCustomTargets,
                cancellation: cancellation,
                scannedAt: request.scannedAt,
                onProgress: otherEntries.isEmpty
                    ? cleanProgress : crashProgress)
            if otherEntries.isEmpty || crashResult.cancelled {
                result = crashResult
            } else {
                let crashBytes = crashResult.deletedAllocatedBytes
                let otherCount = otherEntries.count
                let plainProgress = Self.remapProgress(
                    cleanProgress
                ) { progress in
                    CacheOperationProgress(
                        stage: progress.stage,
                        stepIndex: progress.stepIndex,
                        stepCount: progress.stepCount,
                        completed: progress.completed.map {
                            crashCount + min($0, otherCount)
                        },
                        total: splitTotal,
                        currentLabel: progress.currentLabel,
                        bytesSoFar: progress.bytesSoFar
                            .map { crashBytes &+ $0 })
                }
                let plainResult = session.cacheScanner.clean(
                    entries: otherEntries,
                    exclusions: exclusions,
                    activeCustomTargets: activeCustomTargets,
                    allowedCrashLogPaths:
                        session.grant.crashLogPaths,
                    cancellation: cancellation,
                    scannedAt: request.scannedAt,
                    onProgress: plainProgress
                )
                result = Self.mergeCleanResults(
                    crashResult, plainResult)
            }
        } else {
            result = session.cacheScanner.clean(
                entries: request.entries,
                exclusions: exclusions,
                activeCustomTargets: activeCustomTargets,
                // Plain crash clean only for directories this
                // grant carries (fixture grants); a crash entry
                // whose lease/paths this session dropped is
                // rejected, never purged by bare path.
                allowedCrashLogPaths: session.grant.crashLogPaths,
                cancellation: cancellation,
                scannedAt: request.scannedAt,
                onProgress: cleanProgress
            )
        }
        if result.cancelled || cancellation?.isCancelled == true {
            return AppCacheCleanOutcome(
                result: result,
                rescan: Self.cancelledRescanReport(
                    scannedAt: request.scannedAt))
        }
        onProgress?(CacheOperationProgress(
            stage: .verifyingRescan, stepIndex: 2, stepCount: 2))
        do {
            let outcome = try await scanCaches(
                session: session,
                request: rescan,
                cancellation: cancellation,
                onProgress: rescanProgress
            )
            return AppCacheCleanOutcome(
                result: result, rescan: outcome.report)
        } catch AppEngineError.cancelled {
            return AppCacheCleanOutcome(
                result: result,
                rescan: Self.cancelledRescanReport(
                    scannedAt: request.scannedAt))
        } catch is CancellationError {
            return AppCacheCleanOutcome(
                result: result,
                rescan: Self.cancelledRescanReport(
                    scannedAt: request.scannedAt))
        } catch {
            // A rescan that throws (lease expired during a long
            // clean, root list refused) must not discard what
            // the clean actually deleted: same rule as the
            // cancelled rescan above. The result stands, the
            // rescan is an honest incomplete report, and
            // `rescanFailed` keeps every caller from claiming
            // rescan confirmation it never got.
            return AppCacheCleanOutcome(
                result: result,
                rescan: Self.failedRescanReport(
                    scannedAt: request.scannedAt, error: error),
                rescanFailed: true)
        }
    }

    private static func failedRescanReport(
        scannedAt: Date?, error: any Error
    ) -> CacheScanReport {
        CacheScanReport(
            entries: [], checkedContainers: 0, limitedContainers: 0,
            excludedCount: 0, totalReclaimableLogicalBytes: 0,
            totalReclaimableAllocatedBytes: 0,
            completed: false, cancelled: false,
            notes: [String(
                format: NSLocalizedString(
                    "cleaner.note.rescan_failed_format",
                    comment: ""),
                error.localizedDescription)],
            scannedAt: scannedAt ?? Date())
    }

    private static func cancelledRescanReport(
        scannedAt: Date?
    ) -> CacheScanReport {
        CacheScanReport(
            entries: [], checkedContainers: 0, limitedContainers: 0,
            excludedCount: 0, totalReclaimableLogicalBytes: 0,
            totalReclaimableAllocatedBytes: 0,
            completed: false, cancelled: true,
            notes: [NSLocalizedString(
                "cleaner.note.rescan_skipped_cancelled", comment: "")],
            scannedAt: scannedAt ?? Date())
    }

    private static func mergeCleanResults(
        _ lhs: CacheCleanResult, _ rhs: CacheCleanResult
    ) -> CacheCleanResult {
        CacheCleanResult(
            deletedLogicalBytes: lhs.deletedLogicalBytes
                &+ rhs.deletedLogicalBytes,
            deletedAllocatedBytes: lhs.deletedAllocatedBytes
                &+ rhs.deletedAllocatedBytes,
            deletedItemCount: lhs.deletedItemCount
                + rhs.deletedItemCount,
            cleanedEntryIDs: lhs.cleanedEntryIDs + rhs.cleanedEntryIDs,
            skippedExcludedIDs: lhs.skippedExcludedIDs
                + rhs.skippedExcludedIDs,
            skippedInvalidIDs: lhs.skippedInvalidIDs
                + rhs.skippedInvalidIDs,
            failures: lhs.failures + rhs.failures,
            remainingAllocatedBytesByEntry:
                lhs.remainingAllocatedBytesByEntry.merging(
                    rhs.remainingAllocatedBytesByEntry) { _, new in new },
            cancelled: lhs.cancelled || rhs.cancelled)
    }
}
