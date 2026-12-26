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
    public let postRestoreIdentityVerified: Bool
    public let rereadComplete: Bool

    public init(
        result: AppRestoreExecutionResult,
        verifiedParts: [String],
        mismatchedParts: [String] = [],
        postRestoreIdentityVerified: Bool,
        rereadComplete: Bool
    ) {
        self.result = result
        self.verifiedParts = verifiedParts
        self.mismatchedParts = mismatchedParts
        self.postRestoreIdentityVerified = postRestoreIdentityVerified
        self.rereadComplete = rereadComplete
    }

    /// `true` only when no rollback happened, the journal was cleared, the target identity was
    /// re-verified, and an independent reread confirmed every restored part digest with no mismatch.
    public var isFullyVerified: Bool {
        !result.rolledBack
            && result.journalCleared
            && rereadComplete
            && postRestoreIdentityVerified
            && mismatchedParts.isEmpty
            && Set(verifiedParts) == Set(result.restoredParts)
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

    public init(result: CacheCleanResult, rescan: CacheScanReport) {
        self.result = result
        self.rescan = rescan
    }

    /// `true` only when nothing was cancelled and the engine reported no failures or skipped entries.
    public var isFullyCleaned: Bool {
        !result.cancelled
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
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else {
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

        let reread = try importer.loadAndValidateNativeManifest(
            at: outcome.backupURL,
            expectedBundleID: instance.bundleID,
            expectedInstanceID: instance.id
        )
        guard reread.parts == outcome.manifest.parts,
              reread.partHashes == outcome.manifest.partHashes else {
            throw AppEngineError.backupManifestInvalid(
                "Reread manifest does not match the created backup at \(outcome.backupURL.lastPathComponent)"
            )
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
            guard case .success(let st) = PosixStat.lstat(path: itemPath) else { continue }
            if st.isUnsupportedSpecial { continue }
            if st.isDirectory {
                entries.append(ArchiveEntry(
                    rawName: relative + "/",
                    kind: .directory,
                    size: 0,
                    permissions: st.permissions & 0o777
                ))
            } else if st.isRegular {
                let data = try Data(contentsOf: URL(fileURLWithPath: itemPath), options: .uncached)
                entries.append(ArchiveEntry(
                    rawName: relative,
                    kind: .regularFile,
                    size: UInt64(data.count),
                    permissions: st.permissions & 0o777,
                    data: data
                ))
            } else if st.isSymlink, let target = AppPathSafety.readSymlinkTarget(path: itemPath) {
                entries.append(ArchiveEntry(
                    rawName: relative,
                    kind: .symlink(target: target),
                    size: 0,
                    permissions: st.permissions & 0o777
                ))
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

        let safeName = AppPathSafety.cleanBackupName(suggestedName) ?? "osmium-export"
        let ext: String
        switch format {
        case .zip: ext = "zip"
        case .tar: ext = "tar"
        case .tarGzip: ext = "tar.gz"
        }
        let destination = exportRootURL
            .appendingPathComponent("\(safeName)-\(UUID().uuidString.prefix(8)).\(ext)", isDirectory: false)
        _ = try DurableFileWriter.writeAtomically(payload, to: destination)

        let reread = try ArchiveEngine.readEntries(from: destination)
        guard reread.count == entries.count else {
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

        let identity = try session.resolver.validateInstance(plan.target)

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
                postRestoreIdentityVerified: true,
                rereadComplete: false
            )
        }
        defer { try? FileManager.default.removeItem(at: restaged.stagingRootURL) }

        let requiresNoLiveExtras = plan.mergeSemantics != .preserveExtra
        let protectedEntries = plan.protectedEntries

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
            let diff = try TreeSignatureEngine.compareBackupListing(
                recorded,
                withLiveTree: partPath,
                cancellation: cancellation
            )
            if !diff.unreadable.isEmpty {
                rereadComplete = false
            }
            let backedUpItemsPresent = diff.added.isEmpty && diff.modified.isEmpty
            // Only live-only *files* count as leftovers. The engine deliberately re-creates the
            // target's standard subdirectories after restoring, and protected entries are preserved
            // on purpose, so neither may be treated as an incomplete purge.
            let unexpectedLiveExtras = diff.removed.filter { relative in
                let topLevel = relative.split(separator: "/").first.map(String.init) ?? relative
                if protectedEntries.contains(topLevel) { return false }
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

        return AppRestoreExecutionReceipt(
            result: result,
            verifiedParts: verified,
            mismatchedParts: mismatched,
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
        cancellation: AppCancellationToken? = nil
    ) async throws -> AppCacheScanOutcome {
        let resolved = try session.resolver.resolveAllInstances(
            includeExtensions: false,
            includeGroups: false,
            cancellation: cancellation
        )
        let instances = request.onlyInstanceIDs.map { only in
            resolved.filter { only.contains($0.id) }
        } ?? resolved
        let scanned = session.cacheScanner.scan(
            instances: instances,
            customTargets: request.customTargets,
            crashLogPaths: request.includeCrashLogs ? session.grant.crashLogPaths : [],
            exclusions: request.exclusions,
            minimumDisplayBytes: request.minimumDisplayBytes,
            cancellation: cancellation
        )
        // Denied roots are named in the report: an empty section caused
        // by a refused root must not read as "nothing to clean".
        let deniedNotes = session.grant.deniedRoots.map { state in
            "\(state.name) (\(state.path)) unavailable: \(state.reason ?? "access denied")"
        }
        let report = deniedNotes.isEmpty ? scanned : CacheScanReport(
            entries: scanned.entries,
            checkedContainers: scanned.checkedContainers,
            limitedContainers: scanned.limitedContainers,
            excludedCount: scanned.excludedCount,
            totalReclaimableLogicalBytes: scanned.totalReclaimableLogicalBytes,
            totalReclaimableAllocatedBytes: scanned.totalReclaimableAllocatedBytes,
            totalHardLinkDuplicatesSkipped: scanned.totalHardLinkDuplicatesSkipped,
            completed: scanned.completed,
            cancelled: scanned.cancelled,
            notes: scanned.notes + deniedNotes,
            scannedAt: scanned.scannedAt
        )
        return AppCacheScanOutcome(report: report, instances: instances)
    }

    /// Cleans the selected entries and immediately rescans; success is only reported from the rescan.
    public func cleanCaches(
        session: AppAuthorizedSession,
        request: AppCacheCleanRequest,
        rescan: AppCacheScanRequest,
        cancellation: AppCancellationToken? = nil
    ) async throws -> AppCacheCleanOutcome {
        let result = session.cacheScanner.clean(
            entries: request.entries,
            exclusions: request.exclusions,
            activeCustomTargets: request.customTargets.isEmpty ? nil : request.customTargets,
            cancellation: cancellation,
            scannedAt: request.scannedAt
        )
        let outcome = try await scanCaches(
            session: session,
            request: rescan,
            cancellation: cancellation
        )
        return AppCacheCleanOutcome(result: result, rescan: outcome.report)
    }
}
