import Darwin
import Foundation

/// Scans and safely cleans app caches (`Library/Caches`, `tmp`), validated custom targets, and crash logs.
/// Enforces exclusion rules at both scan time and delete time, deduplicates hard links, verifies container/target
/// inode identity and symlink ancestry before deletion, and supports cooperative cancellation.
///
/// Ported from WQFiles `WQCache.m` and `WQCacheSafety.h`.
public final class CacheScanner: Sendable {
    public static let defaultMinimumDisplayBytes: UInt64 = 64 * 1024
    public static let largeCacheThresholdBytes: UInt64 = 50_000_000

    private let resolver: InstanceResolver?
    private let protectedSystemPrefixes: Set<String>

    public init(
        resolver: InstanceResolver? = nil,
        protectedSystemPrefixes: Set<String> = []
    ) {
        self.resolver = resolver
        self.protectedSystemPrefixes = protectedSystemPrefixes
    }

    // MARK: - Custom Target Validation (WQCacheSafety.h)

    public static func validateCustomTarget(
        relativePath: String,
        existingForSameApp: [String] = []
    ) throws {
        guard AppPathSafety.isValidCustomCacheRelativePath(relativePath) else {
            throw AppEngineError.invalidCustomCacheTarget(
                "Custom target '\(relativePath)' must be at least 2 components under Library, Documents, or tmp, and cannot target Preferences/Cookies/Saved Application State."
            )
        }
        if let overlap = AppPathSafety.customCacheOverlap(relative: relativePath, others: existingForSameApp) {
            throw AppEngineError.invalidCustomCacheTarget(
                "Custom target '\(relativePath)' overlaps \(overlap.isBuiltIn ? "built-in" : "existing") target '\(overlap.overlappingPath)'."
            )
        }
    }

    /// Removes custom entries already covered by another row of the same container (`WQCacheWithoutCovered`).
    public static func withoutCovered(_ entries: [CacheScanEntry]) -> [CacheScanEntry] {
        var kept: [CacheScanEntry] = []
        kept.reserveCapacity(entries.count)
        for item in entries {
            var covered = false
            if let customRel = item.customRelativePath, let container = item.containerPath {
                for other in entries {
                    if other.id == item.id || other.kind == .crashLogs || other.containerPath != container {
                        continue
                    }
                    if let otherCustom = other.customRelativePath {
                        if otherCustom != customRel && AppPathSafety.relativePath(customRel, isInside: otherCustom) {
                            covered = true
                            break
                        }
                    } else {
                        for builtIn in AppPathSafety.builtInCacheRelatives {
                            if AppPathSafety.relativePath(customRel, isInside: builtIn) {
                                covered = true
                                break
                            }
                        }
                        if covered { break }
                    }
                }
            }
            if !covered {
                kept.append(item)
            }
        }
        return kept
    }

    // MARK: - Scan

    public func scan(
        instances: [AppInstance],
        customTargets: [CacheCustomTarget] = [],
        crashLogPaths: [String] = [],
        exclusions: CacheExclusionPolicy = CacheExclusionPolicy(),
        minimumDisplayBytes: UInt64 = 0,
        cancellation: AppCancellationToken? = nil
    ) -> CacheScanReport {
        let scannedAt = Date()
        var effectiveExclusions = exclusions
        effectiveExclusions.protectedPathPrefixes.formUnion(protectedSystemPrefixes)

        var entries: [CacheScanEntry] = []
        var checkedContainers = 0
        var limitedContainers = 0
        var excludedCount = 0
        var totalDuplicatesSkipped = 0
        var notes: [String] = []
        var cancelled = false

        for instance in instances {
            if cancellation?.isCancelled == true {
                cancelled = true
                break
            }
            if instance.isGroupContainer { continue }
            checkedContainers += 1

            let containerPath = AppPathSafety.canonicalPath(instance.dataContainerPath)
            // Osmium's own container is never a clean target: deleting
            // its Caches/tmp by default would eat the running app's state.
            let isOwnContainer = instance.bundleID == Bundle.main.bundleIdentifier
            let isExcluded = isOwnContainer || effectiveExclusions.isExcluded(
                bundleID: instance.bundleID,
                instanceID: instance.id,
                path: containerPath
            )
            if isExcluded {
                excludedCount += 1
            }

            let safeContainer = AppPathSafety.hasNoSymlinkAncestry(containerPath, allowMissingFinal: false)
            let containerIdentity = inspectDirectoryIdentity(at: containerPath)
            let cachesPath = (containerPath as NSString).appendingPathComponent("Library/Caches")
            let tmpPath = (containerPath as NSString).appendingPathComponent("tmp")

            let safeCaches = safeContainer
                && AppPathSafety.targetMatchesContainer(target: cachesPath, container: containerPath, relativePath: "Library/Caches")
            let safeTmp = safeContainer
                && AppPathSafety.targetMatchesContainer(target: tmpPath, container: containerPath, relativePath: "tmp")

            // Deduplicate hard links across Library/Caches and tmp within the same container.
            var containerSeenInodes = Set<FileIdentityKey>()
            let cacheMeasure: TreeMeasurement
            let cacheKnown: Bool
            if safeCaches {
                cacheMeasure = HardLinkDeduplicatingWalker.measureTree(
                    at: cachesPath,
                    seenIdentities: &containerSeenInodes,
                    cancellation: cancellation
                )
                if cacheMeasure.cancelled {
                    cancelled = true
                    break
                }
                cacheKnown = cacheMeasure.inaccessibleCount == 0
            } else {
                cacheMeasure = .empty
                cacheKnown = false
            }

            let tempMeasure: TreeMeasurement
            let tempKnown: Bool
            if safeTmp {
                tempMeasure = HardLinkDeduplicatingWalker.measureTree(
                    at: tmpPath,
                    seenIdentities: &containerSeenInodes,
                    cancellation: cancellation
                )
                if tempMeasure.cancelled {
                    cancelled = true
                    break
                }
                tempKnown = tempMeasure.inaccessibleCount == 0
            } else {
                tempMeasure = .empty
                tempKnown = false
            }

            let dups = cacheMeasure.hardLinkDuplicatesSkipped + tempMeasure.hardLinkDuplicatesSkipped
            totalDuplicatesSkipped += dups

            let limited = !safeContainer || containerIdentity == nil || !cacheKnown || !tempKnown
            if limited {
                limitedContainers += 1
            }

            let totalBytes = cacheMeasure.allocatedBytes + tempMeasure.allocatedBytes
            let totalLogical = cacheMeasure.logicalBytes + tempMeasure.logicalBytes
            if max(totalBytes, totalLogical) >= minimumDisplayBytes || limited || isExcluded {
                let snapshots = [
                    makeTargetSnapshot(path: cachesPath, relativePath: "Library/Caches"),
                    makeTargetSnapshot(path: tmpPath, relativePath: "tmp")
                ]
                entries.append(CacheScanEntry(
                    id: "cache:\(instance.id)",
                    kind: .appCacheAndTemp,
                    instanceID: instance.id,
                    bundleID: instance.bundleID,
                    displayName: instance.displayName,
                    containerPath: containerPath,
                    containerIdentity: containerIdentity,
                    targetSnapshots: snapshots,
                    cacheLogicalBytes: cacheMeasure.logicalBytes,
                    cacheAllocatedBytes: cacheMeasure.allocatedBytes,
                    tempLogicalBytes: tempMeasure.logicalBytes,
                    tempAllocatedBytes: tempMeasure.allocatedBytes,
                    cacheKnown: cacheKnown,
                    tempKnown: tempKnown,
                    limited: limited,
                    excluded: isExcluded,
                    selectedByDefault: !limited && !isExcluded,
                    hardLinkDuplicatesSkipped: dups
                ))
            }

            // Custom targets configured for this instance/bundle
            let matchingCustom = customTargets.filter { target in
                if let targetInstanceID = target.instanceID {
                    return targetInstanceID == instance.id
                }
                return target.bundleID == instance.bundleID
                    && AppPathSafety.canonicalPath(target.containerPath) == containerPath
            }

            for custom in matchingCustom {
                if cancellation?.isCancelled == true {
                    cancelled = true
                    break
                }
                guard AppPathSafety.isValidCustomCacheRelativePath(custom.relativePath) else {
                    notes.append("Skipped invalid custom target \(custom.relativePath) for \(instance.bundleID)")
                    continue
                }
                let fullPath = (containerPath as NSString).appendingPathComponent(custom.relativePath)
                let customExcluded = isExcluded || effectiveExclusions.isExcluded(
                    bundleID: instance.bundleID,
                    instanceID: instance.id,
                    path: fullPath
                )
                let safeTarget = safeContainer && AppPathSafety.targetMatchesContainer(
                    target: fullPath,
                    container: containerPath,
                    relativePath: custom.relativePath
                )

                var customMeasure = TreeMeasurement.empty
                var customKnown = false
                if safeTarget {
                    if custom.isFile {
                        switch PosixStat.lstat(path: fullPath) {
                        case .success(let st) where st.isRegular:
                            customMeasure = TreeMeasurement(
                                logicalBytes: st.logicalSize,
                                allocatedBytes: st.allocatedBytes,
                                fileCount: 1,
                                directoryCount: 0,
                                symlinkCount: 0,
                                hardLinkDuplicatesSkipped: 0,
                                inaccessibleCount: 0,
                                cancelled: false
                            )
                            customKnown = true
                        case .failure(let err) where err.posixErrno == ENOENT:
                            customKnown = true
                        default:
                            customKnown = false
                        }
                    } else {
                        var customSeen = Set<FileIdentityKey>()
                        customMeasure = HardLinkDeduplicatingWalker.measureTree(
                            at: fullPath,
                            seenIdentities: &customSeen,
                            cancellation: cancellation
                        )
                        if customMeasure.cancelled {
                            cancelled = true
                            break
                        }
                        customKnown = customMeasure.inaccessibleCount == 0
                        totalDuplicatesSkipped += customMeasure.hardLinkDuplicatesSkipped
                    }
                }

                let customLimited = !safeTarget || containerIdentity == nil || !customKnown
                entries.append(CacheScanEntry(
                    id: "custom:\(instance.id):\(custom.relativePath)",
                    kind: custom.isFile ? .customFile : .customDirectory,
                    instanceID: instance.id,
                    bundleID: instance.bundleID,
                    displayName: instance.displayName,
                    containerPath: containerPath,
                    containerIdentity: containerIdentity,
                    targetSnapshots: [makeTargetSnapshot(path: fullPath, relativePath: custom.relativePath)],
                    cacheLogicalBytes: customMeasure.logicalBytes,
                    cacheAllocatedBytes: customMeasure.allocatedBytes,
                    tempLogicalBytes: 0,
                    tempAllocatedBytes: 0,
                    cacheKnown: customKnown,
                    tempKnown: true,
                    limited: customLimited,
                    excluded: customExcluded,
                    selectedByDefault: custom.autoSelect && !customLimited && !customExcluded,
                    customRelativePath: custom.relativePath,
                    customIsFile: custom.isFile,
                    customAutoSelect: custom.autoSelect,
                    hardLinkDuplicatesSkipped: customMeasure.hardLinkDuplicatesSkipped
                ))
            }
            if cancelled { break }
        }

        // Optional crash log directories
        if !cancelled && !crashLogPaths.isEmpty {
            var crashLogical: UInt64 = 0
            var crashAllocated: UInt64 = 0
            var crashDups = 0
            var crashLimited = false
            var crashSnapshots: [CacheTargetSnapshot] = []
            var seenCrashInodes = Set<FileIdentityKey>()

            for rawPath in crashLogPaths {
                if cancellation?.isCancelled == true {
                    cancelled = true
                    break
                }
                let canonical = AppPathSafety.canonicalPath(rawPath)
                if effectiveExclusions.isExcluded(bundleID: nil, instanceID: nil, path: canonical) {
                    continue
                }
                guard AppPathSafety.hasNoSymlinkAncestry(canonical, allowMissingFinal: true) else {
                    crashLimited = true
                    continue
                }
                let m = HardLinkDeduplicatingWalker.measureTree(
                    at: canonical,
                    seenIdentities: &seenCrashInodes,
                    cancellation: cancellation
                )
                if m.cancelled {
                    cancelled = true
                    break
                }
                if m.inaccessibleCount > 0 { crashLimited = true }
                crashLogical &+= m.logicalBytes
                crashAllocated &+= m.allocatedBytes
                crashDups += m.hardLinkDuplicatesSkipped
                crashSnapshots.append(makeTargetSnapshot(path: canonical, relativePath: nil))
            }

            if !cancelled && !crashSnapshots.isEmpty && (crashAllocated > 0 || crashLogical > 0 || crashLimited) {
                entries.append(CacheScanEntry(
                    id: "crash-logs",
                    kind: .crashLogs,
                    instanceID: nil,
                    bundleID: nil,
                    displayName: "Crash Logs",
                    containerPath: nil,
                    containerIdentity: nil,
                    targetSnapshots: crashSnapshots,
                    cacheLogicalBytes: crashLogical,
                    cacheAllocatedBytes: crashAllocated,
                    tempLogicalBytes: 0,
                    tempAllocatedBytes: 0,
                    cacheKnown: !crashLimited,
                    tempKnown: true,
                    limited: crashLimited,
                    excluded: false,
                    selectedByDefault: !crashLimited,
                    hardLinkDuplicatesSkipped: crashDups
                ))
            }
        }

        entries.sort { lhs, rhs in
            if lhs.totalAllocatedBytes != rhs.totalAllocatedBytes {
                return lhs.totalAllocatedBytes > rhs.totalAllocatedBytes
            }
            return lhs.totalLogicalBytes > rhs.totalLogicalBytes
        }

        let deduplicatedForTotals = Self.withoutCovered(entries.filter { !$0.excluded && !$0.limited })
        let totalLogical = deduplicatedForTotals.reduce(UInt64(0)) { $0 &+ $1.totalLogicalBytes }
        let totalAllocated = deduplicatedForTotals.reduce(UInt64(0)) { $0 &+ $1.totalAllocatedBytes }

        return CacheScanReport(
            entries: entries,
            checkedContainers: checkedContainers,
            limitedContainers: limitedContainers,
            excludedCount: excludedCount,
            totalReclaimableLogicalBytes: totalLogical,
            totalReclaimableAllocatedBytes: totalAllocated,
            totalHardLinkDuplicatesSkipped: totalDuplicatesSkipped,
            completed: !cancelled && limitedContainers == 0,
            cancelled: cancelled,
            notes: notes,
            scannedAt: scannedAt
        )
    }

    // MARK: - Selection Helpers

    public static func selectLargeEntries(
        from entries: [CacheScanEntry],
        thresholdBytes: UInt64 = largeCacheThresholdBytes
    ) -> [CacheScanEntry] {
        entries.filter { !$0.excluded && !$0.limited && max($0.totalAllocatedBytes, $0.totalLogicalBytes) >= thresholdBytes }
    }

    // MARK: - Safe Clean (WQCache.m)

    /// Cleans the selected entries on disk, re-verifying exclusions, container/target identity, and symlink ancestry
    /// right before touching each target. Excluded and protected items are NEVER deleted.
    public func clean(
        entries: [CacheScanEntry],
        exclusions: CacheExclusionPolicy = CacheExclusionPolicy(),
        activeCustomTargets: [CacheCustomTarget]? = nil,
        cancellation: AppCancellationToken? = nil,
        scannedAt: Date? = nil
    ) -> CacheCleanResult {
        var effectiveExclusions = exclusions
        effectiveExclusions.protectedPathPrefixes.formUnion(protectedSystemPrefixes)

        let deduplicated = Self.withoutCovered(entries)
        var deletedLogical: UInt64 = 0
        var deletedAllocated: UInt64 = 0
        var deletedItems = 0
        var cleanedEntryIDs: [String] = []
        var skippedExcludedIDs: [String] = []
        var skippedInvalidIDs: [String] = []
        var failures: [CacheCleanFailure] = []
        var remainingByEntry: [String: UInt64] = [:]
        var cancelled = false

        for entry in deduplicated {
            if cancellation?.isCancelled == true {
                cancelled = true
                break
            }

            // 1. Ironclad exclusion check (checked AGAIN right before deleting, catching late exclusions!).
            if entry.excluded
                || entry.bundleID == Bundle.main.bundleIdentifier
                || isEntryExcluded(entry, policy: effectiveExclusions) {
                skippedExcludedIDs.append(entry.id)
                continue
            }

            // 2. Reject limited or structurally invalid entries.
            if let invalidReason = validateEntryBeforeDelete(entry, activeCustomTargets: activeCustomTargets) {
                skippedInvalidIDs.append(entry.id)
                failures.append(CacheCleanFailure(
                    entryID: entry.id,
                    path: entry.containerPath ?? entry.targetSnapshots.first?.path ?? entry.id,
                    reason: invalidReason
                ))
                continue
            }

            var entryHadFailure = false
            for snapshot in entry.targetSnapshots {
                if cancellation?.isCancelled == true {
                    cancelled = true
                    break
                }

                // Target-level exclusion guard
                if effectiveExclusions.isExcluded(
                    bundleID: entry.bundleID,
                    instanceID: entry.instanceID,
                    path: snapshot.path
                ) {
                    skippedExcludedIDs.append(entry.id)
                    entryHadFailure = true
                    break
                }

                if !snapshot.existed || !snapshot.identityKnown {
                    continue
                }

                if entry.kind == .customFile {
                    switch deleteCustomRegularFile(snapshot: snapshot) {
                    case .success(let removed):
                        deletedLogical &+= removed.logical
                        deletedAllocated &+= removed.allocated
                        deletedItems += removed.count
                    case .failure(let err):
                        entryHadFailure = true
                        failures.append(CacheCleanFailure(
                            entryID: entry.id,
                            path: snapshot.path,
                            reason: err.localizedDescription
                        ))
                    }
                } else {
                    do {
                        let outcome = try SafeTreeOperations.purgeDirectoryContents(
                            at: snapshot.path,
                            expectedDevice: snapshot.device,
                            expectedInode: snapshot.inode,
                            protectedTopLevel: [AppPathSafety.containerMetadataFileName],
                            cancellation: cancellation,
                            skipModifiedAfter: scannedAt
                        )
                        deletedLogical &+= outcome.deletedLogicalBytes
                        deletedAllocated &+= outcome.deletedAllocatedBytes
                        deletedItems += outcome.deletedItems
                        for failedPath in outcome.failedPaths {
                            entryHadFailure = true
                            failures.append(CacheCleanFailure(
                                entryID: entry.id,
                                path: failedPath,
                                reason: "Failed to remove item"
                            ))
                        }
                        if outcome.cancelled {
                            cancelled = true
                            break
                        }
                    } catch {
                        entryHadFailure = true
                        failures.append(CacheCleanFailure(
                            entryID: entry.id,
                            path: snapshot.path,
                            reason: error.localizedDescription
                        ))
                    }
                }
            }

            // Re-measure remaining space on disk for this entry.
            var remainingSeen = Set<FileIdentityKey>()
            var remainingAllocated: UInt64 = 0
            for snapshot in entry.targetSnapshots where snapshot.existed {
                let m = HardLinkDeduplicatingWalker.measureTree(at: snapshot.path, seenIdentities: &remainingSeen, cancellation: cancellation)
                remainingAllocated &+= m.allocatedBytes
            }
            remainingByEntry[entry.id] = remainingAllocated

            if !entryHadFailure && !cancelled {
                cleanedEntryIDs.append(entry.id)
            }
            if cancelled { break }
        }

        return CacheCleanResult(
            deletedLogicalBytes: deletedLogical,
            deletedAllocatedBytes: deletedAllocated,
            deletedItemCount: deletedItems,
            cleanedEntryIDs: cleanedEntryIDs,
            skippedExcludedIDs: skippedExcludedIDs,
            skippedInvalidIDs: skippedInvalidIDs,
            failures: failures,
            remainingAllocatedBytesByEntry: remainingByEntry,
            cancelled: cancelled
        )
    }

    // MARK: - Validation & Helpers

    private func isEntryExcluded(_ entry: CacheScanEntry, policy: CacheExclusionPolicy) -> Bool {
        if policy.isExcluded(bundleID: entry.bundleID, instanceID: entry.instanceID, path: entry.containerPath) {
            return true
        }
        for snap in entry.targetSnapshots {
            if policy.isExcluded(bundleID: entry.bundleID, instanceID: entry.instanceID, path: snap.path) {
                return true
            }
        }
        return false
    }

    private func validateEntryBeforeDelete(
        _ entry: CacheScanEntry,
        activeCustomTargets: [CacheCustomTarget]?
    ) -> String? {
        if entry.limited {
            return "Entry had limited access during scan"
        }
        if entry.kind == .crashLogs {
            guard !entry.targetSnapshots.isEmpty else {
                return "Crash log targets are empty"
            }
            for snap in entry.targetSnapshots {
                let canonical = AppPathSafety.canonicalPath(snap.path)
                guard AppPathSafety.hasNoSymlinkAncestry(canonical, allowMissingFinal: true) else {
                    return "Crash log target has unsafe symlink ancestry"
                }
                if let mismatch = verifySnapshotIdentity(snap) { return mismatch }
            }
            return nil
        }

        guard let containerPath = entry.containerPath,
              let expectedContainer = entry.containerIdentity else {
            return "Missing container identity"
        }
        let canonicalContainer = AppPathSafety.canonicalPath(containerPath)
        guard AppPathSafety.hasNoSymlinkAncestry(canonicalContainer, allowMissingFinal: false) else {
            return "Container has unsafe symlink ancestry"
        }
        guard case .success(let containerStat) = PosixStat.lstat(path: canonicalContainer),
              containerStat.isDirectory,
              containerStat.device == expectedContainer.device,
              containerStat.inode == expectedContainer.inode else {
            return "Container changed on disk since scan"
        }

        if let customRel = entry.customRelativePath {
            guard AppPathSafety.isValidCustomCacheRelativePath(customRel),
                  entry.targetSnapshots.count == 1,
                  entry.targetSnapshots[0].relativePath == customRel else {
                return "Custom target metadata is invalid"
            }
            if let activeCustomTargets {
                let stillConfigured = activeCustomTargets.contains {
                    $0.bundleID == entry.bundleID && $0.relativePath == customRel
                }
                if !stillConfigured {
                    return "Custom target \(customRel) was removed after scan"
                }
            }
        } else {
            guard entry.targetSnapshots.count == 2 else {
                return "App cache target list is incomplete"
            }
        }

        for snap in entry.targetSnapshots {
            guard let rel = snap.relativePath,
                  AppPathSafety.targetMatchesContainer(target: snap.path, container: canonicalContainer, relativePath: rel) else {
                return "Target path \(snap.path) failed container ancestry safety check"
            }
            if let mismatch = verifySnapshotIdentity(snap) { return mismatch }
        }

        return nil
    }

    private func verifySnapshotIdentity(_ snap: CacheTargetSnapshot) -> String? {
        switch PosixStat.lstat(path: snap.path) {
        case .failure(let err):
            if !snap.existed && (err.posixErrno == ENOENT || err.posixErrno == ENOTDIR) {
                return nil
            }
            return "\(snap.path) is no longer accessible"
        case .success(let st):
            if !snap.existed {
                return "\(snap.path) appeared after scan"
            }
            guard snap.identityKnown,
                  st.device == snap.device,
                  st.inode == snap.inode,
                  st.fileType == snap.fileTypeMode else {
                return "\(snap.path) changed identity after scan"
            }
            return nil
        }
    }

    private func deleteCustomRegularFile(
        snapshot: CacheTargetSnapshot
    ) -> Result<(logical: UInt64, allocated: UInt64, count: Int), Error> {
        let parentPath = (snapshot.path as NSString).deletingLastPathComponent
        let fileName = (snapshot.path as NSString).lastPathComponent
        let parentFD = AppPathSafety.openDirectoryNoFollow(parentPath)
        guard parentFD >= 0 else {
            if errno == ENOENT { return .success((0, 0, 0)) }
            return .failure(AppEngineError.protectedSystemPath(snapshot.path))
        }
        defer { Darwin.close(parentFD) }

        switch PosixStat.fstatat(dirFD: parentFD, name: fileName) {
        case .failure(let err):
            if err.posixErrno == ENOENT { return .success((0, 0, 0)) }
            return .failure(AppEngineError.ioFailed("Cannot stat \(fileName)"))
        case .success(let st):
            guard st.isRegular, st.device == snapshot.device, st.inode == snapshot.inode else {
                return .failure(AppEngineError.targetChangedSinceScan(snapshot.path))
            }
            let rc = fileName.withCString { Darwin.unlinkat(parentFD, $0, 0) }
            guard rc == 0 else {
                return .failure(AppEngineError.ioFailed("Cannot unlink \(fileName): \(String(cString: strerror(errno)))"))
            }
            return .success((st.logicalSize, st.allocatedBytes, 1))
        }
    }

    private func inspectDirectoryIdentity(at path: String) -> ContainerFileIdentity? {
        guard case .success(let st) = PosixStat.lstat(path: path), st.isDirectory else { return nil }
        return ContainerFileIdentity(
            device: st.device,
            inode: st.inode,
            mode: st.fileType,
            canonicalPath: path
        )
    }

    private func makeTargetSnapshot(path: String, relativePath: String?) -> CacheTargetSnapshot {
        switch PosixStat.lstat(path: path) {
        case .success(let st):
            return CacheTargetSnapshot(
                path: path,
                relativePath: relativePath,
                existed: true,
                identityKnown: true,
                device: st.device,
                inode: st.inode,
                fileTypeMode: st.fileType
            )
        case .failure:
            return CacheTargetSnapshot(
                path: path,
                relativePath: relativePath,
                existed: false,
                identityKnown: false,
                device: 0,
                inode: 0,
                fileTypeMode: 0
            )
        }
    }
}
