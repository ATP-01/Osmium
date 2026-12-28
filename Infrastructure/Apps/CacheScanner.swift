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
    /// A row only covers when it can actually clean what it
    /// covers: an excluded/limited covering row, a custom-kind
    /// row with no (or invalid) custom metadata covering via the
    /// built-ins, or — when `activeCustomTargets` is given, as
    /// plain clean passes it — a custom row no longer configured
    /// would otherwise make the covered row vanish with no
    /// cleaned, skipped, or failed record while nothing deleted
    /// it (stage 17; totals callers pass nil and already filter
    /// excluded/limited rows out). Stage 18: a custom *file*
    /// row cannot cover anything (deleting the file deletes no
    /// subtree), and plain clean additionally passes
    /// `eligibleCoverIndices` — rows that pass the same
    /// exclusion + structural/identity validation the clean
    /// loop applies — because a cover excluded by the current
    /// policy, own-bundle, or rejected as stale/forged would
    /// otherwise still make the covered row vanish with no
    /// record while nothing deleted it.
    public static func withoutCovered(
        _ entries: [CacheScanEntry],
        activeCustomTargets: [CacheCustomTarget]? = nil,
        eligibleCoverIndices: Set<Int>? = nil
    ) -> [CacheScanEntry] {
        partitionCovered(
            entries, activeCustomTargets: activeCustomTargets,
            eligibleCoverIndices: eligibleCoverIndices).kept
    }

    /// `withoutCovered` plus which row covers each removed row.
    /// Plain clean needs the pairing (stage 19): eligibility is
    /// checked before the round, but a cover can still fail at
    /// its own turn (target recreated while earlier entries
    /// cleaned, purge hit an unreadable subtree) — the covered
    /// row must then earn its own record instead of vanishing
    /// on a cover that never cleaned it.
    static func partitionCovered(
        _ entries: [CacheScanEntry],
        activeCustomTargets: [CacheCustomTarget]? = nil,
        eligibleCoverIndices: Set<Int>? = nil
    ) -> (kept: [CacheScanEntry],
          covered: [(entry: CacheScanEntry, coverID: String)]) {
        var kept: [CacheScanEntry] = []
        var coveredRows: [(entry: CacheScanEntry, coverID: String)] = []
        kept.reserveCapacity(entries.count)
        for item in entries {
            var coveredBy: String?
            // Only custom rows can be covered. A forged crash/app
            // entry carrying a customRelativePath inside a
            // built-in target vanished here silently — no
            // cleaned, skipped, or failed record — instead of
            // reaching validateEntryBeforeDelete, which rejects
            // that metadata by kind (stage 16).
            if item.kind == .customDirectory
                || item.kind == .customFile,
               let customRel = item.customRelativePath,
               // Stage 26: only a valid custom relative can be
               // covered. A forged "Library/Caches/../../Documents"
               // is lexically inside a built-in, so coverage made
               // it vanish with no record while the cover purged
               // only Caches; invalid rows must reach validation
               // and be rejected there.
               AppPathSafety.isValidCustomCacheRelativePath(customRel),
               let container = item.containerPath {
                for (otherIndex, other) in entries.enumerated() {
                    // Container spelling is case-insensitive on
                    // APFS, like the relative paths below: a
                    // case-variant container is the same
                    // container, not a distinct uncovered row.
                    if other.id == item.id || other.kind == .crashLogs
                        || other.containerPath?.lowercased()
                            != container.lowercased()
                        || other.excluded || other.limited {
                        continue
                    }
                    if let eligibleCoverIndices,
                       !eligibleCoverIndices.contains(otherIndex) {
                        continue
                    }
                    if let otherCustom = other.customRelativePath {
                        // Only a directory purge deletes a
                        // subtree; a custom file row naming a
                        // prefix of the covered row deletes
                        // just itself (stage 18).
                        guard other.kind == .customDirectory,
                              AppPathSafety.isValidCustomCacheRelativePath(otherCustom),
                              AppPathSafety.customCacheOverlap(
                                relative: otherCustom, others: []) == nil
                        else { continue }
                        if let activeCustomTargets,
                           !activeCustomTargets.contains(where: {
                               $0.bundleID.lowercased()
                                   == other.bundleID?.lowercased()
                                   && $0.relativePath.lowercased()
                                       == otherCustom.lowercased()
                                   && $0.isFile
                                       == (other.kind == .customFile)
                                   && ($0.instanceID == nil
                                       || $0.instanceID?.lowercased()
                                           == other.instanceID?.lowercased())
                                   && AppPathSafety.canonicalPath(
                                       $0.containerPath).lowercased()
                                       == AppPathSafety.canonicalPath(
                                           container).lowercased()
                           }) {
                            continue
                        }
                        // Case-fold-equal spellings are the same
                        // target, not coverage: relativePath is
                        // case-insensitive (APFS), so an exact !=
                        // guard let two case-variant rows cover
                        // each other and both vanished from
                        // totals and from plain clean (no cleaned,
                        // skipped, or failed record). Equal rows
                        // stay, exactly like exact duplicates;
                        // only a strictly containing row covers.
                        if otherCustom.lowercased() != customRel.lowercased()
                            && AppPathSafety.relativePath(customRel, isInside: otherCustom) {
                            coveredBy = other.id
                            break
                        }
                    } else if other.kind == .appCacheAndTemp {
                        for builtIn in AppPathSafety.builtInCacheRelatives {
                            if AppPathSafety.relativePath(customRel, isInside: builtIn) {
                                coveredBy = other.id
                                break
                            }
                        }
                        if coveredBy != nil { break }
                    }
                }
            }
            if let coveredBy {
                coveredRows.append((item, coveredBy))
            } else {
                kept.append(item)
            }
        }
        return (kept, coveredRows)
    }

    /// Scan-side mirror of clean's per-target exclusion for
    /// the built-in entry (`isEntryExcluded` / cleanFD's
    /// target check): either clean target
    /// (`Library/Caches`, `tmp`) excluded in either
    /// direction excludes the whole entry, because clean
    /// skips the entry when any one snapshot is excluded.
    /// `isExcluded(path: target)` catches a protected
    /// prefix at the target or above it but below the
    /// container (e.g. `…/Library`, `…/tmp` itself), which
    /// neither the container check nor
    /// `containsProtectedPath` (strictly under the target)
    /// sees; the reverse check catches a protected prefix
    /// inside the target, which purging would delete.
    /// Shared by the plain and FD scans (and the FD
    /// dead-lease remainder count) so the marking cannot
    /// drift between routes or from clean.
    static func mainTargetsExcluded(
        bundleID: String?, instanceID: String?,
        containerPath: String,
        exclusions: CacheExclusionPolicy
    ) -> Bool {
        ["Library/Caches", "tmp"].contains { relative in
            let target = containerPath + "/" + relative
            return exclusions.isExcluded(
                bundleID: bundleID, instanceID: instanceID,
                path: target)
                || exclusions.containsProtectedPath(under: target)
        }
    }

    // MARK: - Scan

    public func scan(
        instances: [AppInstance],
        customTargets: [CacheCustomTarget] = [],
        crashLogPaths: [String] = [],
        exclusions: CacheExclusionPolicy = CacheExclusionPolicy(),
        minimumDisplayBytes: UInt64 = 0,
        cancellation: AppCancellationToken? = nil,
        onProgress: CacheProgressCallback? = nil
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
        // Stage 35: seed from the token — an empty instance
        // list never enters the loop that sets this, and a
        // cancelled scan read completed/cacheable.
        var cancelled = cancellation?.isCancelled == true
        // Stage 29: a skipped invalid custom target was not
        // checked; the report must not read completed (and
        // replay from cache / return a fake zero) over it.
        var invalidCustomTargets = false

        let deduplicated = Self.deduplicatedInstances(instances)
        let measureTotal = deduplicated.filter {
            !$0.isGroupContainer
        }.count
        var measuredBytes: UInt64 = 0
        onProgress?(CacheOperationProgress(
            stage: .measuringCaches,
            completed: 0, total: measureTotal, bytesSoFar: 0))
        for instance in deduplicated {
            if cancellation?.isCancelled == true {
                cancelled = true
                break
            }
            if instance.isGroupContainer { continue }
            onProgress?(CacheOperationProgress(
                stage: .measuringCaches,
                completed: checkedContainers, total: measureTotal,
                currentLabel: instance.displayName,
                bytesSoFar: measuredBytes))
            checkedContainers += 1

            let containerPath = AppPathSafety.canonicalPath(instance.dataContainerPath)
            // Osmium's own container is never a clean target: deleting
            // its Caches/tmp by default would eat the running app's state.
            let isOwnContainer = Self.isOwnBundle(instance.bundleID)
            let containerExcluded = isOwnContainer || effectiveExclusions.isExcluded(
                bundleID: instance.bundleID,
                instanceID: instance.id,
                path: containerPath
            )
            // Scan-side marking mirrors clean per target
            // (see mainTargetsExcluded): a protected prefix
            // at, above, or under either clean target
            // excludes the entry here, not only when clean
            // re-checks it — otherwise the row scans as
            // selectable/reclaimable and only fails at
            // delete time. Target-level, not
            // container-level: a protected path elsewhere
            // in the container is not purged with
            // Caches/tmp.
            let isExcluded = containerExcluded
                || Self.mainTargetsExcluded(
                    bundleID: instance.bundleID,
                    instanceID: instance.id,
                    containerPath: containerPath,
                    exclusions: effectiveExclusions)
            if isExcluded {
                excludedCount += 1
            }

            let safeContainer = AppPathSafety.hasNoSymlinkAncestry(containerPath, allowMissingFinal: false)
            let containerIdentity = inspectDirectoryIdentity(at: containerPath)
            // Stage 28: verify a carried identity against the
            // container now at the path, exactly as the FD scan
            // does (stage 27). Measuring a replaced container
            // under the old bundle ID let clean purge the new
            // occupant's cache as the old app's — the fresh
            // identity made every clean check pass.
            // Stage 29: missing on either side is unverified,
            // not verified — a nil carried identity adopted the
            // fresh one (replaced container purged as the old
            // app), and a nil actual identity still measured
            // the occupant under the old bundle ID.
            let identityMismatch =
                instance.dataIdentity == nil
                || containerIdentity == nil
                || instance.dataIdentity?.device
                    != containerIdentity?.device
                || instance.dataIdentity?.inode
                    != containerIdentity?.inode
            let cachesPath = (containerPath as NSString).appendingPathComponent("Library/Caches")
            let tmpPath = (containerPath as NSString).appendingPathComponent("tmp")

            let safeCaches = safeContainer && !identityMismatch
                && AppPathSafety.targetMatchesContainer(target: cachesPath, container: containerPath, relativePath: "Library/Caches")
            let safeTmp = safeContainer && !identityMismatch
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
                cacheKnown = Self.directoryMeasureKnown(
                    path: cachesPath, measure: cacheMeasure)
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
                tempKnown = Self.directoryMeasureKnown(
                    path: tmpPath, measure: tempMeasure)
            } else {
                tempMeasure = .empty
                tempKnown = false
            }

            let dups = cacheMeasure.hardLinkDuplicatesSkipped + tempMeasure.hardLinkDuplicatesSkipped
            totalDuplicatesSkipped += dups

            let limited = !safeContainer || containerIdentity == nil
                || identityMismatch || !cacheKnown || !tempKnown
                || instance.metadataSource == .directoryName
            // An excluded row is a designed skip: its limitedness
            // must not poison `completed` (and with it the scan
            // cache) for every other container (stage 20).
            if limited && (!isExcluded
                || instance.metadataSource == .directoryName) {
                limitedContainers += 1
            }

            let totalBytes = cacheMeasure.allocatedBytes &+ tempMeasure.allocatedBytes
            let totalLogical = cacheMeasure.logicalBytes &+ tempMeasure.logicalBytes
            // Same caliber as the report's reclaimable
            // allocated total the UI shows at the end:
            // allocated bytes of rows that will actually be
            // listed. max(allocated, logical) over every
            // measured container (incl. below-threshold
            // ones) could exceed the final total (gate
            // stage 2).
            if !limited && !isExcluded,
               max(totalBytes, totalLogical)
                   >= minimumDisplayBytes {
                measuredBytes &+= totalBytes
            }
            if max(totalBytes, totalLogical) >= minimumDisplayBytes || limited || isExcluded {
                // A replaced container's targets are not this
                // instance's snapshots (stage 28, as FD).
                let snapshots = identityMismatch
                    ? [Self.unknownPlainSnapshot(
                           path: cachesPath,
                           relativePath: "Library/Caches"),
                       Self.unknownPlainSnapshot(
                           path: tmpPath, relativePath: "tmp")]
                    : [makeTargetSnapshot(path: cachesPath, relativePath: "Library/Caches"),
                       makeTargetSnapshot(path: tmpPath, relativePath: "tmp")]
                entries.append(CacheScanEntry(
                    id: "cache:\(instance.id):\(containerPath)",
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
                    hardLinkDuplicatesSkipped: dups,
                    identityVerified:
                        instance.metadataSource != .directoryName
                ))
            }

            // Custom targets configured for this instance/bundle
            let matchingCustom = Self.deduplicatedCustomTargets(
                customTargets.filter { target in
                if let targetInstanceID = target.instanceID {
                    // Case-folded (stage 43, as exclusion
                    // stage 42): instance IDs embed bundle/path
                    // spelling, so a persisted target under an
                    // older spelling is the same container, not
                    // an unmatched target a completed scan
                    // silently skipped.
                    return targetInstanceID.lowercased()
                        == instance.id.lowercased()
                }
                // Case-folded bundle/container match, as in
                // the FD scan (stage 33).
                return target.bundleID.lowercased()
                    == instance.bundleID.lowercased()
                    && AppPathSafety.canonicalPath(
                        target.containerPath).lowercased()
                        == containerPath.lowercased()
            })

            for custom in matchingCustom {
                if cancellation?.isCancelled == true {
                    cancelled = true
                    break
                }
                guard AppPathSafety.isValidCustomCacheRelativePath(custom.relativePath),
                      AppPathSafety.customCacheOverlap(
                        relative: custom.relativePath, others: []) == nil
                else {
                    invalidCustomTargets = true
                    notes.append(String(
                        format: NSLocalizedString(
                            "cleaner.note.custom_target_skipped_invalid_format",
                            comment: ""),
                        custom.relativePath, instance.bundleID))
                    continue
                }
                let fullPath = (containerPath as NSString).appendingPathComponent(custom.relativePath)
                let customExcluded = containerExcluded || effectiveExclusions.isExcluded(
                    bundleID: instance.bundleID,
                    instanceID: instance.id,
                    path: fullPath
                ) || effectiveExclusions.containsProtectedPath(
                    under: fullPath)
                let safeTarget = safeContainer && !identityMismatch && AppPathSafety.targetMatchesContainer(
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
                        customKnown = Self.directoryMeasureKnown(
                            path: fullPath, measure: customMeasure)
                        totalDuplicatesSkipped += customMeasure.hardLinkDuplicatesSkipped
                    }
                }

                let customLimited = !safeTarget || containerIdentity == nil
                    || identityMismatch || !customKnown
                    || instance.metadataSource == .directoryName
                // Plain scan never counted custom limited rows, so
                // `completed` read true (and replayed from cache)
                // while a custom target was unmeasured (stage 20).
                if customLimited && (!customExcluded
                    || instance.metadataSource == .directoryName) {
                    limitedContainers += 1
                }
                entries.append(CacheScanEntry(
                    // Kind in the ID (stage 32): deduplication
                    // keeps a file and a directory target for the
                    // same relative path (only one can match the
                    // on-disk type), and without the kind both
                    // rows shared one ID — SwiftUI identity,
                    // selection and the remaining-by-entry map
                    // all conflated them.
                    id: "custom-\(custom.isFile ? "file" : "dir"):\(instance.id):\(containerPath):\(custom.relativePath)",
                    kind: custom.isFile ? .customFile : .customDirectory,
                    instanceID: instance.id,
                    bundleID: instance.bundleID,
                    displayName: instance.displayName,
                    containerPath: containerPath,
                    containerIdentity: containerIdentity,
                    targetSnapshots: [identityMismatch
                        ? Self.unknownPlainSnapshot(
                            path: fullPath,
                            relativePath: custom.relativePath)
                        : makeTargetSnapshot(path: fullPath, relativePath: custom.relativePath)],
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
                    hardLinkDuplicatesSkipped: customMeasure.hardLinkDuplicatesSkipped,
                    identityVerified:
                        instance.metadataSource != .directoryName
                ))
            }
            if cancelled { break }
        }

        if !cancelled {
            onProgress?(CacheOperationProgress(
                stage: .measuringCaches,
                completed: checkedContainers, total: measureTotal,
                bytesSoFar: measuredBytes))
        }
        // Optional crash log directories
        if !cancelled && !crashLogPaths.isEmpty {
            onProgress?(CacheOperationProgress(
                stage: .scanningCrashLogs))
            var crashLogical: UInt64 = 0
            var crashAllocated: UInt64 = 0
            var crashDups = 0
            var crashLimited = false
            var crashExcluded = false
            var crashSnapshots: [CacheTargetSnapshot] = []
            var seenCrashInodes = Set<FileIdentityKey>()
            var seenCrashPaths = Set<String>()

            for rawPath in crashLogPaths {
                if cancellation?.isCancelled == true {
                    cancelled = true
                    break
                }
                let canonical = AppPathSafety.canonicalPath(rawPath)
                // Duplicate crash paths mint duplicate snapshots
                // clean validation then rejects wholesale.
                guard seenCrashPaths.insert(
                    canonical.lowercased()).inserted
                else { continue }
                // Mirror the FD crash scan: an excluded crash
                // path still measures and lands as an excluded
                // entry (counted below), never dropped — dropping
                // it left no entry and no excluded count, as if
                // crash logs had been checked and found empty.
                // Any one excluded path excludes the aggregate
                // entry, exactly as clean skips the entry when
                // any one snapshot is excluded.
                if effectiveExclusions.isExcluded(bundleID: nil, instanceID: nil, path: canonical)
                    || effectiveExclusions.containsProtectedPath(
                        under: canonical) {
                    crashExcluded = true
                }
                guard AppPathSafety.hasNoSymlinkAncestry(canonical, allowMissingFinal: true) else {
                    // Record the snapshot too (stage 20): dropping
                    // it left no crash entry at all and a completed
                    // report, as if crash logs had been checked
                    // and found empty. The entry is limited, so
                    // clean validation rejects it untouched.
                    crashLimited = true
                    crashSnapshots.append(
                        makeTargetSnapshot(path: canonical, relativePath: nil))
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
                if !Self.directoryMeasureKnown(
                    path: canonical, measure: m) {
                    crashLimited = true
                }
                crashLogical &+= m.logicalBytes
                crashAllocated &+= m.allocatedBytes
                crashDups += m.hardLinkDuplicatesSkipped
                crashSnapshots.append(makeTargetSnapshot(path: canonical, relativePath: nil))
            }

            if !cancelled && crashLimited && !crashExcluded {
                // Crash limitedness counts toward `completed`
                // exactly like the FD path; plain scan used to
                // report completed (cacheable) over it (stage 20).
                // An excluded crash row is a designed skip: its
                // limitedness must not poison `completed`, as in
                // the FD scan.
                limitedContainers += 1
            }
            if !cancelled && !crashSnapshots.isEmpty && (crashAllocated > 0 || crashLogical > 0 || crashLimited) {
                if crashExcluded { excludedCount += 1 }
                entries.append(CacheScanEntry(
                    id: "crash-logs",
                    kind: .crashLogs,
                    instanceID: nil,
                    bundleID: nil,
                    displayName: NSLocalizedString(
                        "cleaner.entry.crash", comment: ""),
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
                    excluded: crashExcluded,
                    selectedByDefault: !crashLimited && !crashExcluded,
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

        let deduplicatedForTotals = Self.withoutCovered(entries.filter {
            !$0.excluded && !$0.limited && $0.identityVerified
        })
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
            completed: !cancelled && limitedContainers == 0
                && !invalidCustomTargets,
            cancelled: cancelled,
            // Limited rows are enumerated; only invalid
            // custom targets went entirely unscanned.
            hasUnscannedScope: invalidCustomTargets,
            notes: notes,
            scannedAt: scannedAt
        )
    }

    /// Duplicate instance rows for one container would
    /// double-count every total and mint duplicate entry IDs;
    /// first occurrence wins (stage 29). The key is the
    /// canonical container alone (stage 31): a native instance
    /// ID embeds the raw path spelling, so keying on ID +
    /// canonical path let `/var/...` vs `/private/var/...`
    /// (and case-variant) spellings of one native container
    /// through as two rows. The group flag stays in the key:
    /// a group row sharing an app container's path is skipped
    /// by the scan loops and must not shadow the app row.
    static func deduplicatedInstances(
        _ instances: [AppInstance]
    ) -> [AppInstance] {
        var seen = Set<String>()
        return instances.filter { instance in
            var canonical = AppPathSafety.canonicalPath(
                instance.dataContainerPath)
            // canonicalPath only resolves /var when the parent
            // exists; normalize the spelling lexically too.
            if canonical.hasPrefix("/var/") {
                canonical = "/private" + canonical
            }
            return seen.insert(
                canonical.lowercased()
                    + "|" + (instance.isGroupContainer
                        ? "group" : "app")
            ).inserted
        }
    }

    /// Duplicate custom targets for one instance (case-variant
    /// spellings are the same target on APFS) likewise mint
    /// duplicate rows whose bytes totals count twice.
    static func deduplicatedCustomTargets(
        _ targets: [CacheCustomTarget]
    ) -> [CacheCustomTarget] {
        var seen = Set<String>()
        return targets.filter {
            seen.insert(
                $0.relativePath.lowercased()
                    + "|" + ($0.isFile ? "file" : "dir")
            ).inserted
        }
    }

    // MARK: - Selection Helpers

    public static func selectLargeEntries(
        from entries: [CacheScanEntry],
        thresholdBytes: UInt64 = largeCacheThresholdBytes
    ) -> [CacheScanEntry] {
        entries.filter {
            !$0.excluded && !$0.limited && $0.identityVerified
                && max($0.totalAllocatedBytes, $0.totalLogicalBytes) >= thresholdBytes
        }
    }

    /// Items modified after the scan cutoff are kept by design;
    /// the entry is not cleaned and the kept count is recorded
    /// instead of silently reporting success.
    static func skippedNewerFailure(
        entryID: String, path: String, count: Int
    ) -> CacheCleanFailure {
        CacheCleanFailure(
            entryID: entryID, path: path,
            reason: String(
                format: NSLocalizedString(
                    "cleaner.failure.modified_after_scan_format",
                    comment: ""),
                Int64(count)))
    }

    // MARK: - Safe Clean (WQCache.m)

    /// Cleans the selected entries on disk, re-verifying exclusions, container/target identity, and symlink ancestry
    /// right before touching each target. Excluded and protected items are NEVER deleted.
    public func clean(
        entries: [CacheScanEntry],
        exclusions: CacheExclusionPolicy = CacheExclusionPolicy(),
        // Default empty, never "no check": a custom entry whose
        // target is not in this list was removed after the scan
        // (or never configured) and must not delete.
        activeCustomTargets: [CacheCustomTarget] = [],
        // Same rule for crash logs (stage 15): the plain path
        // may purge only crash directories the current grant
        // actually carries. Default empty rejects every crash
        // entry instead of trusting its snapshot path — the FD
        // path already pins the one CrashReporter directory,
        // and a forged/stale plain entry naming any other
        // directory (identity matching) purged it unchecked.
        allowedCrashLogPaths: [String] = [],
        cancellation: AppCancellationToken? = nil,
        scannedAt: Date? = nil,
        onProgress: CacheProgressCallback? = nil
    ) -> CacheCleanResult {
        var effectiveExclusions = exclusions
        effectiveExclusions.protectedPathPrefixes.formUnion(protectedSystemPrefixes)

        // Cover eligibility (stage 18): only a row that itself
        // passes this clean's exclusion and validation checks
        // may make a covered row disappear. A cover excluded by
        // the current policy / own bundle, or stale/forged
        // (identity, snapshot list, symlink ancestry), is
        // skipped or rejected in the loop below — the covered
        // row must stay and earn its own record instead of
        // vanishing while nothing deleted it.
        let eligibleCoverIndices = Set(entries.indices.filter { index in
            let entry = entries[index]
            return !entry.excluded
                && !Self.isOwnBundle(entry.bundleID)
                && !isEntryExcluded(entry, policy: effectiveExclusions)
                && validateEntryBeforeDelete(
                    entry, activeCustomTargets: activeCustomTargets,
                    allowedCrashLogPaths: allowedCrashLogPaths) == nil
        })
        let partition = Self.partitionCovered(
            entries, activeCustomTargets: activeCustomTargets,
            eligibleCoverIndices: eligibleCoverIndices)
        // Transitive covered counts: a chain outer>mid>inner
        // partitions inner under mid, which is not a kept row,
        // so counting only direct covers left the progress bar
        // short of the total when the outer row cleaned the
        // whole chain. Each kept row counts every row under
        // it, however deep.
        var directCoveredIDs: [String: [String]] = [:]
        for covered in partition.covered {
            directCoveredIDs[covered.coverID, default: []]
                .append(covered.entry.id)
        }
        var coveredCounts: [String: Int] = [:]
        for entry in partition.kept {
            var seen = Set<String>()
            var stack = directCoveredIDs[entry.id] ?? []
            while let id = stack.popLast() {
                if seen.insert(id).inserted {
                    stack += directCoveredIDs[id] ?? []
                }
            }
            if !seen.isEmpty {
                coveredCounts[entry.id] = seen.count
            }
        }
        let rawFirst = cleanDeduplicated(
            entries: partition.kept,
            effectiveExclusions: effectiveExclusions,
            activeCustomTargets: activeCustomTargets,
            allowedCrashLogPaths: allowedCrashLogPaths,
            cancellation: cancellation, scannedAt: scannedAt,
            onProgress: onProgress,
            progressTotal: entries.count,
            coveredCounts: coveredCounts)
        // A covered row whose cover cleaned was cleaned by
        // that purge — count it cleaned, transitively down a
        // chain, instead of leaving it with no record while
        // the cleaned count and selection pruning treat it
        // as untouched. Covers that failed or were skipped
        // earn their covered rows nothing here; those rows
        // retry below for their own record. Applied before
        // the cancelled return too: rows a cleaned cover
        // already purged stay cleaned whatever cancelled
        // afterwards.
        var cleanedEntryIDs = rawFirst.cleanedEntryIDs
        var cleanedIDSet = Set(cleanedEntryIDs)
        var progressed = true
        while progressed {
            progressed = false
            for covered in partition.covered
            where cleanedIDSet.contains(covered.coverID)
                && !cleanedIDSet.contains(covered.entry.id) {
                cleanedIDSet.insert(covered.entry.id)
                cleanedEntryIDs.append(covered.entry.id)
                progressed = true
            }
        }
        let first = CacheCleanResult(
            deletedLogicalBytes: rawFirst.deletedLogicalBytes,
            deletedAllocatedBytes: rawFirst.deletedAllocatedBytes,
            deletedItemCount: rawFirst.deletedItemCount,
            cleanedEntryIDs: cleanedEntryIDs,
            skippedExcludedIDs: rawFirst.skippedExcludedIDs,
            skippedInvalidIDs: rawFirst.skippedInvalidIDs,
            failures: rawFirst.failures,
            remainingAllocatedBytesByEntry:
                rawFirst.remainingAllocatedBytesByEntry,
            cancelled: rawFirst.cancelled)
        // Stage 19: eligibility was proven before the round, not
        // at the cover's turn. A cover that then failed or was
        // skipped never cleaned the row it covered, so that row
        // gets its own pass (and its own cleaned/skipped/failed
        // record) instead of vanishing. Recursion re-partitions
        // the retry set, so a chain outer>mid>inner unwinds one
        // level per pass and always terminates: strict
        // containment is acyclic, so some row is never covered.
        // A cancelled round records nothing further, exactly
        // like entries after the cancellation point.
        if first.cancelled { return first }
        let retry = partition.covered
            .filter { !first.cleanedEntryIDs.contains($0.coverID) }
            .map(\.entry)
        if retry.isEmpty { return first }
        // Retry rows were not counted under their failed
        // covers (see cleanDeduplicated), so offset this
        // pass by the rows already decided and add its
        // deleted bytes to the first pass's: one monotonic
        // bar reaching entries.count only when the retry
        // actually finishes (gate stage 2).
        let retryProgress: CacheProgressCallback?
        if let onProgress {
            let baseCompleted = entries.count - retry.count
            let baseBytes = first.deletedAllocatedBytes
            let retryTotal = retry.count
            let total = entries.count
            retryProgress = { progress in
                onProgress(CacheOperationProgress(
                    stage: progress.stage,
                    completed: progress.completed.map {
                        min(baseCompleted
                            + min($0, retryTotal), total)
                    },
                    total: total,
                    currentLabel: progress.currentLabel,
                    bytesSoFar: progress.bytesSoFar
                        .map { baseBytes &+ $0 }))
            }
        } else {
            retryProgress = nil
        }
        let second = clean(
            entries: retry, exclusions: exclusions,
            activeCustomTargets: activeCustomTargets,
            allowedCrashLogPaths: allowedCrashLogPaths,
            cancellation: cancellation, scannedAt: scannedAt,
            onProgress: retryProgress)
        return CacheCleanResult(
            deletedLogicalBytes: first.deletedLogicalBytes
                &+ second.deletedLogicalBytes,
            deletedAllocatedBytes: first.deletedAllocatedBytes
                &+ second.deletedAllocatedBytes,
            deletedItemCount: first.deletedItemCount
                + second.deletedItemCount,
            cleanedEntryIDs: first.cleanedEntryIDs
                + second.cleanedEntryIDs,
            skippedExcludedIDs: first.skippedExcludedIDs
                + second.skippedExcludedIDs,
            skippedInvalidIDs: first.skippedInvalidIDs
                + second.skippedInvalidIDs,
            failures: first.failures + second.failures,
            remainingAllocatedBytesByEntry:
                first.remainingAllocatedBytesByEntry.merging(
                    second.remainingAllocatedBytesByEntry) { _, new in
                    new
                },
            cancelled: first.cancelled || second.cancelled)
    }

    private func cleanDeduplicated(
        entries deduplicated: [CacheScanEntry],
        effectiveExclusions: CacheExclusionPolicy,
        activeCustomTargets: [CacheCustomTarget],
        allowedCrashLogPaths: [String],
        cancellation: AppCancellationToken?,
        scannedAt: Date?,
        onProgress: CacheProgressCallback? = nil,
        progressTotal: Int = 0,
        coveredCounts: [String: Int] = [:]
    ) -> CacheCleanResult {
        var deletedLogical: UInt64 = 0
        var deletedAllocated: UInt64 = 0
        var deletedItems = 0
        var cleanedEntryIDs: [String] = []
        var skippedExcludedIDs: [String] = []
        var skippedInvalidIDs: [String] = []
        var failures: [CacheCleanFailure] = []
        var remainingByEntry: [String: UInt64] = [:]
        var cancelled = cancellation?.isCancelled == true

        // Covered rows removed by partition are not separate
        // work, but they are part of the selected total:
        // each cover counts its covered rows once it has
        // actually cleaned, so completed reaches
        // progressTotal instead of stalling at kept.count
        // (agy 0.3.9 P2) — but a cover that fails or is
        // skipped leaves its covered rows for the recursive
        // retry, and counting them here showed 100% while
        // that retry was still deleting (gate stage 2).
        // The retry reports offset by the rows this pass
        // decided, so the bar never goes backwards.
        var coveredCounted = 0
        onProgress?(CacheOperationProgress(
            stage: .cleaningEntries,
            completed: 0, total: progressTotal, bytesSoFar: 0))
        for (entryIndex, entry) in deduplicated.enumerated() {
            if cancellation?.isCancelled == true {
                cancelled = true
                break
            }
            onProgress?(CacheOperationProgress(
                stage: .cleaningEntries,
                completed: min(
                    entryIndex + coveredCounted,
                    progressTotal),
                total: progressTotal,
                currentLabel: entry.displayName,
                bytesSoFar: deletedAllocated))
            defer {
                if cleanedEntryIDs.contains(entry.id) {
                    coveredCounted += coveredCounts[entry.id] ?? 0
                }
            }

            // 1. Ironclad exclusion check (checked AGAIN right before deleting, catching late exclusions!).
            // Both identifiers optional: nil == nil must not
            // read as "our own container" (crash-log/custom
            // entries may carry no bundle ID).
            let isOwnBundle = Self.isOwnBundle(entry.bundleID)
            if entry.excluded
                || isOwnBundle
                || isEntryExcluded(entry, policy: effectiveExclusions) {
                skippedExcludedIDs.append(entry.id)
                continue
            }

            // 2. Reject limited or structurally invalid entries.
            if let invalidReason = validateEntryBeforeDelete(
                entry, activeCustomTargets: activeCustomTargets,
                allowedCrashLogPaths: allowedCrashLogPaths) {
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
                    // Missing at scan time: validation already
                    // rejects a target that appeared by then,
                    // but one appearing in the window since is
                    // not what the user reviewed — keep it and
                    // fail the entry, exactly like cleanFD,
                    // instead of reporting cleaned while the new
                    // target sits untouched (stage 18). An
                    // unreadable probe is not proof of absence.
                    switch PosixStat.lstat(path: snapshot.path) {
                    case .success:
                        entryHadFailure = true
                        failures.append(CacheCleanFailure(
                            entryID: entry.id,
                            path: snapshot.path,
                            reason: AppEngineError
                                .targetChangedSinceScan(snapshot.path)
                                .localizedDescription))
                    case .failure(let err)
                    where err.posixErrno == ENOENT
                        || err.posixErrno == ENOTDIR:
                        break
                    case .failure(let err):
                        entryHadFailure = true
                        failures.append(CacheCleanFailure(
                            entryID: entry.id,
                            path: snapshot.path,
                            reason: err.localizedDescription))
                    }
                    continue
                }

                if entry.kind == .customFile {
                    switch deleteCustomRegularFile(
                        snapshot: snapshot,
                        skipModifiedAfter: scannedAt) {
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
                            // The purge root is the target itself
                            // (Caches/tmp/custom/crash), never a
                            // container root: protecting the
                            // metadata name here would keep a
                            // same-named cache file and still
                            // report the entry cleaned.
                            protectedTopLevel: [],
                            cancellation: cancellation,
                            skipModifiedAfter: scannedAt
                        )
                        deletedLogical &+= outcome.deletedLogicalBytes
                        deletedAllocated &+= outcome.deletedAllocatedBytes
                        deletedItems += outcome.deletedItems
                        if outcome.skippedNewerItems > 0 {
                            entryHadFailure = true
                            failures.append(Self.skippedNewerFailure(
                                entryID: entry.id,
                                path: snapshot.path,
                                count: outcome.skippedNewerItems))
                        }
                        for failedPath in outcome.failedPaths {
                            entryHadFailure = true
                            failures.append(CacheCleanFailure(
                                entryID: entry.id,
                                path: failedPath,
                                reason: NSLocalizedString("cleaner.failure.failed_to_remove_item", comment: "")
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

            // Re-measure remaining space on disk for this entry,
            // recorded only when every target measured known and
            // the clean was not cancelled — the same rule as the
            // FD path. All snapshots, not only scan-time-existing
            // ones (stage 18): a target that appeared after the
            // scan is residual too, and excluding it reported a
            // remaining size that was never measured. A still-
            // missing target measures known-empty.
            if !cancelled {
                var remainingSeen = Set<FileIdentityKey>()
                var remainingAllocated: UInt64 = 0
                var remeasureKnown = true
                for snapshot in entry.targetSnapshots {
                    // Type must still match the entry kind
                    // (stage 21): measureTree counts a regular
                    // file root as bytes and a symlink/fifo root
                    // as known-empty, so a directory target
                    // swapped for a file/symlink (or a custom
                    // file swapped for a directory) reported a
                    // remaining size that was never the target's
                    // residual. The FD re-measure already reads
                    // a type mismatch as unknown; plain matches.
                    // A still-missing target is known-empty.
                    switch PosixStat.lstat(path: snapshot.path) {
                    case .success(let st)
                    where entry.kind == .customFile
                        ? st.isRegular : st.isDirectory:
                        break
                    case .failure(let err)
                    where err.posixErrno == ENOENT:
                        continue
                    default:
                        remeasureKnown = false
                    }
                    if !remeasureKnown { break }
                    let m = HardLinkDeduplicatingWalker.measureTree(
                        at: snapshot.path,
                        seenIdentities: &remainingSeen,
                        cancellation: cancellation)
                    if m.cancelled {
                        // Cancellation during the re-measure is
                        // still cancellation (stage 19): the
                        // entry must not read cleaned and the
                        // result must not read uncancelled just
                        // because the purge itself finished.
                        cancelled = true
                        remeasureKnown = false
                        break
                    }
                    if m.inaccessibleCount > 0 {
                        remeasureKnown = false
                        break
                    }
                    remainingAllocated &+= m.allocatedBytes
                }
                if remeasureKnown {
                    remainingByEntry[entry.id] = remainingAllocated
                }
            }

            if !entryHadFailure && !cancelled {
                cleanedEntryIDs.append(entry.id)
            }
            if cancelled { break }
        }
        if !cancelled {
            onProgress?(CacheOperationProgress(
                stage: .cleaningEntries,
                completed: min(
                    deduplicated.count + coveredCounted,
                    progressTotal),
                total: progressTotal,
                bytesSoFar: deletedAllocated))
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
            // Reverse direction: a protected prefix under the
            // snapshot would be purged with its contents.
            if policy.containsProtectedPath(under: snap.path) {
                return true
            }
        }
        return false
    }

    private func validateEntryBeforeDelete(
        _ entry: CacheScanEntry,
        activeCustomTargets: [CacheCustomTarget],
        allowedCrashLogPaths: [String]
    ) -> String? {
        if entry.limited || !entry.identityVerified {
            return NSLocalizedString("cleaner.failure.limited_access", comment: "")
        }
        if entry.kind == .crashLogs {
            // Mirror the FD crash whitelist (stage 15): kind
            // alone never authorizes a directory. Every named
            // snapshot must be a crash directory the current
            // grant carries, with no custom/container metadata
            // smuggling a second target past the check.
            guard entry.customRelativePath == nil,
                  !entry.targetSnapshots.isEmpty else {
                return NSLocalizedString("cleaner.failure.crash_target_invalid", comment: "")
            }
            let allowed = Set(allowedCrashLogPaths.map {
                AppPathSafety.canonicalPath($0)
            })
            var seenPaths = Set<String>()
            for snap in entry.targetSnapshots {
                let canonical = AppPathSafety.canonicalPath(snap.path)
                let containerPathMatches = entry.containerPath.map {
                    AppPathSafety.canonicalPath($0) == canonical
                } ?? true
                let containerIdentityMatches =
                    entry.containerIdentity.map {
                        snap.identityKnown
                            && $0.device == snap.device
                            && $0.inode == snap.inode
                    } ?? true
                guard snap.relativePath == nil,
                      allowed.contains(canonical),
                      seenPaths.insert(canonical).inserted,
                      containerPathMatches,
                      containerIdentityMatches
                else {
                    return NSLocalizedString("cleaner.failure.crash_target_not_in_grant", comment: "")
                }
                guard AppPathSafety.hasNoSymlinkAncestry(canonical, allowMissingFinal: true) else {
                    return String(
                        format: NSLocalizedString(
                            "cleaner.failure.unsafe_symlink_ancestry_format",
                            comment: ""),
                        canonical)
                }
                if let mismatch = verifySnapshotIdentity(snap) { return mismatch }
            }
            return nil
        }

        guard let containerPath = entry.containerPath,
              let expectedContainer = entry.containerIdentity else {
            return NSLocalizedString("cleaner.failure.missing_container_identity", comment: "")
        }
        let canonicalContainer = AppPathSafety.canonicalPath(containerPath)
        guard AppPathSafety.hasNoSymlinkAncestry(canonicalContainer, allowMissingFinal: false) else {
            return String(
                format: NSLocalizedString(
                    "cleaner.failure.unsafe_symlink_ancestry_format",
                    comment: ""),
                canonicalContainer)
        }
        guard case .success(let containerStat) = PosixStat.lstat(path: canonicalContainer),
              containerStat.isDirectory,
              containerStat.device == expectedContainer.device,
              containerStat.inode == expectedContainer.inode else {
            return NSLocalizedString("cleaner.failure.container_changed", comment: "")
        }

        // Kind decides the whitelist, exactly as in cleanFD:
        // keying off customRelativePath presence let a forged
        // app-cache entry name Documents/Library/Preferences
        // snapshots (count 2, identity matching) and purge them,
        // and a custom-kind entry with no customRelativePath
        // fell into the same unchecked branch.
        if entry.kind == .customDirectory
            || entry.kind == .customFile {
            guard let customRel = entry.customRelativePath,
                  AppPathSafety.isValidCustomCacheRelativePath(customRel),
                  AppPathSafety.customCacheOverlap(
                    relative: customRel, others: []) == nil,
                  entry.targetSnapshots.count == 1,
                  entry.targetSnapshots[0].relativePath == customRel else {
                return NSLocalizedString("cleaner.failure.custom_target_invalid", comment: "")
            }
            let stillConfigured = activeCustomTargets.contains {
                $0.bundleID.lowercased()
                    == entry.bundleID?.lowercased()
                    && $0.relativePath.lowercased()
                        == customRel.lowercased()
                    && $0.isFile == (entry.kind == .customFile)
                    && ($0.instanceID == nil
                        || $0.instanceID?.lowercased()
                            == entry.instanceID?.lowercased())
                    && AppPathSafety.canonicalPath(
                        $0.containerPath).lowercased()
                        == canonicalContainer.lowercased()
            }
            if !stillConfigured {
                return String(
                    format: NSLocalizedString(
                        "cleaner.failure.custom_target_removed_format",
                        comment: ""),
                    customRel)
            }
        } else {
            guard entry.kind == .appCacheAndTemp,
                  entry.customRelativePath == nil,
                  entry.targetSnapshots.count == 2,
                  Set(entry.targetSnapshots.compactMap(\.relativePath))
                    == Set(AppPathSafety.builtInCacheRelatives) else {
                return NSLocalizedString("cleaner.failure.target_list_incomplete", comment: "")
            }
        }

        for snap in entry.targetSnapshots {
            guard let rel = snap.relativePath,
                  AppPathSafety.targetMatchesContainer(target: snap.path, container: canonicalContainer, relativePath: rel) else {
                return String(
                    format: NSLocalizedString(
                        "cleaner.failure.target_ancestry_failed_format",
                        comment: ""),
                    snap.path)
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
            return String(
                    format: NSLocalizedString(
                        "cleaner.failure.target_no_longer_accessible_format",
                        comment: ""),
                    snap.path)
        case .success(let st):
            if !snap.existed {
                return String(
                format: NSLocalizedString(
                    "cleaner.failure.target_appeared_format",
                    comment: ""),
                snap.path)
            }
            guard snap.identityKnown,
                  st.device == snap.device,
                  st.inode == snap.inode,
                  st.fileType == snap.fileTypeMode else {
                return String(
                format: NSLocalizedString(
                    "cleaner.failure.target_changed_identity_format",
                    comment: ""),
                snap.path)
            }
            return nil
        }
    }

    private func deleteCustomRegularFile(
        snapshot: CacheTargetSnapshot,
        skipModifiedAfter: Date? = nil
    ) -> Result<(logical: UInt64, allocated: UInt64, count: Int), Error> {
        let parentPath = (snapshot.path as NSString).deletingLastPathComponent
        let fileName = (snapshot.path as NSString).lastPathComponent
        let parentFD = AppPathSafety.openDirectoryNoFollow(parentPath)
        guard parentFD >= 0 else {
            if errno == ENOENT { return .success((0, 0, 0)) }
            return .failure(AppEngineError.protectedSystemPath(snapshot.path))
        }
        defer { Darwin.close(parentFD) }
        do {
            return .success(try Self.deleteCustomFile(
                parentFD: parentFD, fileName: fileName,
                snapshot: snapshot,
                skipModifiedAfter: skipModifiedAfter))
        } catch {
            return .failure(error)
        }
    }

    /// Deletes one custom regular file below an open parent
    /// descriptor; shared by the plain and FD clean paths so
    /// their identity/TOCTOU discipline cannot drift apart.
    static func deleteCustomFile(
        parentFD: Int32, fileName: String,
        snapshot: CacheTargetSnapshot,
        skipModifiedAfter: Date? = nil
    ) throws -> (logical: UInt64, allocated: UInt64, count: Int) {
        func verify(_ st: PosixStat) throws {
            guard st.isRegular, st.device == snapshot.device,
                  st.inode == snapshot.inode
            else {
                throw AppEngineError.targetChangedSinceScan(
                    snapshot.path)
            }
            // Same inode, overwritten after the scan: not what
            // the user reviewed.
            if let skipModifiedAfter,
               Double(st.mtimeSec) + Double(st.mtimeNsec) / 1e9
                   > skipModifiedAfter.timeIntervalSince1970 {
                throw AppEngineError.targetChangedSinceScan(
                    snapshot.path)
            }
        }
        func unlink() throws -> Bool {
            let (rc, code) = fileName.withCString {
                let r = Darwin.unlinkat(parentFD, $0, 0)
                return (r, errno)
            }
            if rc == 0 { return true }
            if code == ENOENT { return false }
            throw AppEngineError.ioFailed(String(
                format: NSLocalizedString(
                    "cleaner.failure.cannot_unlink_format", comment: ""),
                snapshot.path, String(cString: strerror(code))))
        }
        func freed(_ st: PosixStat)
            -> (logical: UInt64, allocated: UInt64, count: Int)
        {
            // Freed bytes only on last link (Low8).
            let last = st.nlink <= 1
            return (last ? st.logicalSize : 0,
                    last ? st.allocatedBytes : 0, 1)
        }
        // TOCTOU guard (Grok R2 Low7): open O_NOFOLLOW, fstat
        // the descriptor, unlink by name, then require nlink
        // dropped by exactly one; a swapped-in name is failure,
        // never counted cleaned. O_NONBLOCK: a fifo swapped in
        // after validation must not block the open forever.
        let fileFD = fileName.withCString {
            Darwin.openat(
                parentFD, $0,
                O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard fileFD >= 0 else {
            let code = errno
            if code == ENOENT { return (0, 0, 0) }
            // Stage 19: an unreadable file (EACCES/EPERM) or fd
            // exhaustion (EMFILE/ENFILE) gets the same name-
            // unlink fallback purge already uses — directory
            // write permission is what authorizes deletion, and
            // refusing stranded a selected custom file on every
            // clean. Identity/mtime are verified by fstatat
            // first, and the name must be gone afterwards; a
            // name that reappears is failure, never counted.
            guard code == EACCES || code == EPERM
                    || code == EMFILE || code == ENFILE
            else {
                throw AppEngineError.ioFailed(String(
                    format: NSLocalizedString(
                        "cleaner.failure.cannot_stat_format",
                        comment: ""),
                    snapshot.path))
            }
            let st: PosixStat
            switch PosixStat.fstatat(dirFD: parentFD, name: fileName) {
            case .success(let stat): st = stat
            case .failure(let err):
                if err.posixErrno == ENOENT
                    || err.posixErrno == ENOTDIR {
                    return (0, 0, 0)
                }
                throw AppEngineError.ioFailed(String(
                    format: NSLocalizedString(
                        "cleaner.failure.cannot_stat_format",
                        comment: ""),
                    snapshot.path))
            }
            try verify(st)
            guard try unlink() else { return (0, 0, 0) }
            switch PosixStat.fstatat(dirFD: parentFD, name: fileName) {
            case .failure(let err)
            where err.posixErrno == ENOENT
                || err.posixErrno == ENOTDIR:
                return freed(st)
            default:
                throw AppEngineError.targetChangedSinceScan(
                    snapshot.path)
            }
        }
        defer { Darwin.close(fileFD) }
        guard case .success(let st) = PosixStat.fstat(fd: fileFD)
        else {
            throw AppEngineError.ioFailed(String(
                format: NSLocalizedString(
                    "cleaner.failure.cannot_stat_format", comment: ""),
                snapshot.path))
        }
        try verify(st)
        guard try unlink() else { return (0, 0, 0) }
        guard case .success(let after) = PosixStat.fstat(fd: fileFD),
              after.inode == st.inode,
              after.nlink == st.nlink - 1
        else {
            throw AppEngineError.targetChangedSinceScan(snapshot.path)
        }
        return freed(st)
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

    /// A directory target's measure is known only when the
    /// target is a directory (or still missing) and the walk
    /// saw everything (stage 21). `measureTree` counts a
    /// regular-file root as reclaimable bytes and a fifo root
    /// as known-empty, so plain scan called a Caches/tmp/
    /// custom/crash target that is really a file known,
    /// selected it by default, and completed — while clean's
    /// purge could only fail ENOTDIR on it. The FD measure
    /// already reads a non-directory target as limited.
    private static func directoryMeasureKnown(
        path: String, measure: TreeMeasurement
    ) -> Bool {
        guard measure.inaccessibleCount == 0 else { return false }
        switch PosixStat.lstat(path: path) {
        case .success(let st):
            return st.isDirectory
        case .failure(let err):
            return err.posixErrno == ENOENT
        }
    }

    private static func unknownPlainSnapshot(
        path: String, relativePath: String?
    ) -> CacheTargetSnapshot {
        CacheTargetSnapshot(
            path: path, relativePath: relativePath,
            existed: false, identityKnown: false,
            device: 0, inode: 0, fileTypeMode: 0)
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
