import Darwin
import Foundation

/// FD-based cache scan/clean under a held App Data root lease.
///
/// 0.3.5 scanned 0 containers on device: the grant lease was held
/// but enumeration/identity/measurement all used plain paths, which
/// a consumed sandbox extension does not reliably cover, and every
/// failure was swallowed as an empty list. Here every step is a
/// descriptor walk from the lease: root list, per-container child
/// lease (zero daemon acquisitions, serialized), metadata read,
/// openat measure/purge. Diagnostics counts separate "listed",
/// "identified" and "identity unreadable" so a partial scan can
/// never masquerade as "nothing to clean".
///
/// Cancellation contract, shared with the plain-path scanner:
/// scan returns a report with `cancelled == true`, clean returns a
/// result with `cancelled == true`; neither throws for a cancelled
/// token, and a cancelled clean is never reported as skipped or
/// failed entries.
extension CacheScanner {
    struct FDEnumeration {
        let instances: [AppInstance]
        /// UUID-named container directories listed under the root.
        /// Non-UUID entries are not app data containers and are
        /// excluded before counting.
        let listedContainers: Int
        let identityUnreadable: Int
        /// UUID-fallback unknown containers (.directoryName):
        /// counted separately from identityUnreadable so a
        /// scoped rescan that misses its target cannot read
        /// completed over containers nobody identified
        /// (audit G6/A2).
        let unidentifiedContainers: Int
        let cancelled: Bool
        /// A LiveContainer host container was enumerated. Its
        /// guest instances (host-local Documents/Data/Application
        /// and the shared App Group) are not walked by this FD
        /// enumeration — the plain resolver finds them, this
        /// route cannot yet — so a full scan over a host must
        /// report incomplete instead of completed/not-found
        /// over guests nobody checked (stage 34).
        let liveContainerGuestsUnchecked: Bool
    }

    /// Result of measuring one target directory/file by descriptor.
    struct MeasureTargetResult: Sendable {
        let measure: TreeMeasurement
        /// False when the target could not be fully measured
        /// (permission failure, unknown identity, ...). A missing
        /// target is known-empty, not unknown.
        let known: Bool
        let snapshot: CacheTargetSnapshot
        let seen: Set<FileIdentityKey>
    }

    struct CrashLogFDOutcome {
        let entry: CacheScanEntry?
        let cancelled: Bool
    }

    struct CustomScanFDResult {
        let entries: [CacheScanEntry]
        let limitedCount: Int
        let duplicates: Int
        let cancelled: Bool
        /// The walk stopped early (dead root lease) with custom
        /// targets still unchecked: entries are partial and the
        /// merged report must not read completed/cacheable.
        let incomplete: Bool
        let notes: [String]
    }

    /// True only when both identifiers are present and equal.
    /// Comparing two optionals directly would call nil == nil
    /// "our own container" (crash-log entries have no bundle ID).
    static func isOwnBundle(_ bundleID: String?) -> Bool {
        guard let bundleID, let own = Bundle.main.bundleIdentifier
        else { return false }
        // Stage 31: bundle IDs are case-insensitive in
        // practice (stage 30 exclusion rule); a case-variant
        // spelling of our own bundle is still our container,
        // never a clean target.
        return bundleID.lowercased() == own.lowercased()
    }

    static func enumerateInstancesFD(
        appDataLease: any AccessLease,
        roots: AppContainerRoots,
        displayNames: [String: String] = [:],
        cancellation: AppCancellationToken? = nil,
        onProgress: CacheProgressCallback? = nil
    ) async throws -> FDEnumeration {
        // Root listing is one daemon-backed call with no
        // countable total: indeterminate stage text only.
        onProgress?(CacheOperationProgress(stage: .listingContainers))
        // A root-lease failure here aborts the scan: continuing
        // would count every container as unreadable and present a
        // dead lease as an empty catalog.
        let listed: [AccessEntry]
        do {
            listed = try await appDataLease.list()
        } catch is CancellationError {
            return FDEnumeration(
                instances: [], listedContainers: 0,
                identityUnreadable: 0, unidentifiedContainers: 0,
                cancelled: true,
                liveContainerGuestsUnchecked: false)
        }
        // Container directories are UUID-named; anything else under
        // the root is not an app data container and is neither
        // counted nor probed.
        let entries = listed
            .filter {
                $0.isDirectory
                    && UUID(uuidString: $0.file.relativePath) != nil
            }
            .sorted { $0.file.relativePath < $1.file.relativePath }
        var instances: [AppInstance] = []
        var unreadable = 0
        var unidentified = 0
        var cancelled = cancellation?.isCancelled == true
        var liveContainerHostSeen = false
        onProgress?(CacheOperationProgress(
            stage: .identifyingContainers,
            completed: 0, total: entries.count))
        for (entryIndex, entry) in entries.enumerated() {
            // Real count: containers already identified before
            // this one (final  total/total emitted after loop).
            onProgress?(CacheOperationProgress(
                stage: .identifyingContainers,
                completed: entryIndex, total: entries.count))
            if cancellation?.isCancelled == true {
                cancelled = true
                break
            }
            let name = entry.file.relativePath
            let child: any AccessLease
            do {
                child = try await appDataLease.childLease(directory: [name])
            } catch is CancellationError {
                cancelled = true
                break
            } catch {
                // Per-container failure is limited, but a dead root
                // lease fails every child the same way: abort
                // instead of walking the whole root counting
                // unreadable containers.
                if await appDataLease.isEnded { throw error }
                unreadable += 1
                continue
            }
            let identified: (String, AppMetadataSource)?
            do {
                identified = try await readMetadataIdentifier(child: child)
            } catch is CancellationError {
                await child.close()
                cancelled = true
                break
            }
            // Host detection mirrors InstanceResolver, and runs
            // before the identity guard below: a host whose
            // identity is unreadable still may carry guests.
            if identified?.0.lowercased().contains("livecontainer")
                == true {
                liveContainerHostSeen = true
            }
            var identity: ContainerFileIdentity?
            if let workspace = child as? DirectoryWorkspace {
                do {
                    if let st = try await
                        rootIdentityPropagatingCancellation(workspace) {
                        identity = ContainerFileIdentity(
                            device: st.device, inode: st.inode,
                            mode: st.fileType,
                            canonicalPath: AppPathSafety
                                .canonicalPath(
                                    roots.applicationDataRoot
                                        + "/" + name))
                    }
                } catch is CancellationError {
                    await child.close()
                    cancelled = true
                    break
                } catch {}
            }
            await child.close()
            if cancellation?.isCancelled == true {
                cancelled = true
                break
            }
            // Stage 29: a bundle ID paired with no identity is
            // not an identified container. Appending it let the
            // scan adopt whatever identity the path held by
            // then — a replaced container measured and purged
            // as the old app, with identityUnreadable still 0
            // and the report completed. Omit and count it,
            // exactly like an unreadable identifier.
            guard identity != nil else {
                unreadable += 1
                continue
            }
            // Canonical spelling (stage 33): the plain resolver
            // canonicalizes container paths, and the native
            // instance ID embeds the path — a raw /var-spelled
            // root minted a different instance (and entry) ID
            // for the same container on this route.
            let containerPath = AppPathSafety.canonicalPath(
                roots.applicationDataRoot + "/" + name)
            // 0.3.7: identity metadata unreadable but the
            // container itself verified (device/inode from the
            // child descriptor) — scan it by UUID as an unknown
            // app instead of checking 0 containers (device
            // 2026-12-28: 419 listed, 419 identity-unreadable,
            // 0 checked). scanFD marks directoryName rows
            // limited and never selected by default, so the
            // report stays honestly partial.
            let bundleID = identified?.0
            if bundleID == nil { unidentified += 1 }
            let resolvedBundleID = bundleID ?? name.lowercased()
            instances.append(AppInstance(
                deviceID: roots.deviceID,
                bundleID: resolvedBundleID,
                // Display name from the caller's catalog mapping
                // (keyed by container path, then bundle ID) when
                // available; the bundle ID is the honest fallback,
                // never an invented name.
                displayName: displayNames[containerPath]
                    ?? displayNames[
                        roots.applicationDataRoot + "/" + name]
                    ?? displayNames[resolvedBundleID]
                    ?? displayNames[resolvedBundleID.lowercased()]
                    // Unknown rows carry the UUID as display
                    // name; the UI localizes the unknown-
                    // container label (audit G7).
                    ?? resolvedBundleID,
                origin: .native,
                containerKind: .application,
                dataContainerPath: containerPath,
                dataIdentity: identity,
                metadataSource: identified?.1 ?? .directoryName))
        }
        if !cancelled {
            onProgress?(CacheOperationProgress(
                stage: .identifyingContainers,
                completed: entries.count, total: entries.count))
        }
        return FDEnumeration(
            instances: instances,
            listedContainers: entries.count,
            identityUnreadable: unreadable,
            unidentifiedContainers: unidentified,
            cancelled: cancelled,
            liveContainerGuestsUnchecked: liveContainerHostSeen)
    }

    private static func readMetadataIdentifier(
        child: any AccessLease
    ) async throws -> (String, AppMetadataSource)? {
        // Cancellation propagates: swallowing it as "identity
        // unreadable" would keep walking every container.
        // 0.3.7: read the metadata file directly first. The
        // old route listed the whole container root to find
        // it, and DirectoryWorkspace.list() throws when ANY
        // entry's fstatat fails — one stat-denied entry made
        // every container identity-unreadable (device
        // 2026-12-28: 419/419). A direct capped read needs
        // only the metadata file itself.
        if let data = try await readMetadataData(
                child: child,
                name: AppPathSafety.containerMetadataFileName),
           let identifier = AppPathSafety.containerIdentity(
                from: data) {
            return (identifier, .containerMetadata)
        }
        // Xattr next (audit G7): one fgetxattr on the child
        // descriptor beats listing the whole container root,
        // whose list() throws on any stat-denied entry.
        if let identifier = try await readIdentityXattr(
                child: child) {
            return (identifier, .extendedAttribute)
        }
        // Case-variant on-disk spelling (stage 52) last: APFS
        // is case-insensitive, so the direct read above
        // already opens it; the listing fallback only matters
        // when the direct read failed for another reason and a
        // differently-spelled entry exists.
        let entries: [AccessEntry]
        do { entries = try await child.list() }
        catch is CancellationError { throw CancellationError() }
        catch { entries = [] }
        if let metadata = entries.first(where: {
                $0.file.relativePath.lowercased()
                    == AppPathSafety.containerMetadataFileName
                        .lowercased()
                    && $0.file.relativePath
                        != AppPathSafety.containerMetadataFileName
            }),
           metadata.file.bytes > 0,
           metadata.file.bytes <= 1_048_576,
           let data = try await readMetadataData(
               child: child,
               name: metadata.file.relativePath),
           let identifier = AppPathSafety.containerIdentity(
               from: data) {
            return (identifier, .containerMetadata)
        }
        return nil
    }

    private static func readIdentityXattr(
        child: any AccessLease
    ) async throws -> String? {
        guard let workspace = child as? DirectoryWorkspace
        else { return nil }
        do {
            return try await workspace.withRootFD(for: .list) {
                rootFD in
                // Both spellings, shared list (audit R2).
                for name in AppPathSafety
                    .containerIdentityXattrNames {
                    let length = name.withCString {
                        Darwin.fgetxattr(rootFD, $0, nil, 0, 0, 0)
                    }
                    guard length > 0, length <= 65_536 else {
                        continue
                    }
                    var buffer = [UInt8](
                        repeating: 0, count: length)
                    let read = name.withCString {
                        Darwin.fgetxattr(
                            rootFD, $0, &buffer, length, 0, 0)
                    }
                    guard read == length,
                          let identifier = AppPathSafety
                            .containerIdentity(from: Data(buffer))
                    else { continue }
                    return identifier
                }
                return nil
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch { return nil }
    }

    private static func readMetadataData(
        child: any AccessLease, name: String
    ) async throws -> Data? {
        do {
            // Capped read (stage 29): the list-stage size check
            // is a stat, not a bound on the read — a metadata
            // file grown/swapped between list and read was read
            // whole into memory. Over-cap is identity
            // unreadable, never a partial plist.
            guard let workspace = child as? DirectoryWorkspace
            else { return nil }
            return try await workspace.readCapped(
                name, maxBytes: 1_048_576)
        } catch is CancellationError {
            throw CancellationError()
        } catch { return nil }
    }

    /// rootIdentity that propagates cancellation instead of
    /// swallowing it as a missing identity via `try?`.
    private static func rootIdentityPropagatingCancellation(
        _ workspace: DirectoryWorkspace
    ) async throws -> PosixStat? {
        do { return try await workspace.rootIdentity() }
        catch is CancellationError { throw CancellationError() }
        catch { return nil }
    }

    /// Scans Library/Caches + tmp for each instance under the root
    /// lease. Serialized child leases; ENOENT target = known empty,
    /// permission failure = limited entry, never a silent zero.
    func scanFD(
        appDataLease: any AccessLease,
        crashLogLease: (any AccessLease)? = nil,
        crashLogLeaseIsLeaf: Bool = false,
        instances: [AppInstance],
        exclusions: CacheExclusionPolicy,
        minimumDisplayBytes: UInt64,
        cancellation: AppCancellationToken? = nil,
        onProgress: CacheProgressCallback? = nil
    ) async -> CacheScanReport {
        let scannedAt = Date()
        var entries: [CacheScanEntry] = []
        var checked = 0
        var limitedCount = 0
        var excludedCount = 0
        var duplicates = 0
        var cancelled = cancellation?.isCancelled == true
        var leaseEnded = false
        var notes: [String] = []

        let deduplicated = Self.deduplicatedInstances(instances)
        let measureTotal = deduplicated.filter {
            !$0.isGroupContainer
        }.count
        var measuredBytes: UInt64 = 0
        onProgress?(CacheOperationProgress(
            stage: .measuringCaches,
            completed: 0, total: measureTotal, bytesSoFar: 0))
        for (instanceIndex, instance) in deduplicated.enumerated() {
            if cancellation?.isCancelled == true {
                cancelled = true
                break
            }
            if instance.isGroupContainer { continue }
            onProgress?(CacheOperationProgress(
                stage: .measuringCaches,
                completed: checked, total: measureTotal,
                currentLabel: instance.displayName,
                bytesSoFar: measuredBytes))
            checked += 1
            let containerName = (instance.dataContainerPath as NSString)
                .lastPathComponent
            // Scan-side marking mirrors clean per target,
            // as in the plain scanner (see
            // mainTargetsExcluded): a protected prefix at,
            // above, or under either clean target excludes
            // the entry here (target-level, not
            // container-level), not only at delete time.
            let isExcluded = Self.isOwnBundle(instance.bundleID)
                || exclusions.isExcluded(
                    bundleID: instance.bundleID,
                    instanceID: instance.id,
                    path: instance.dataContainerPath)
                || Self.mainTargetsExcluded(
                    bundleID: instance.bundleID,
                    instanceID: instance.id,
                    containerPath: instance.dataContainerPath,
                    exclusions: exclusions)
            if isExcluded { excludedCount += 1 }

            var cacheMeasure = TreeMeasurement.empty
            var tempMeasure = TreeMeasurement.empty
            var cacheKnown = false
            var tempKnown = false
            var snapshots: [CacheTargetSnapshot] = []
            var containerIdentity = instance.dataIdentity
            var identityMismatch = false

            // Only UUID-named containers may be walked; anything
            // else is a limited entry, never a descriptor walk
            // into an arbitrary directory name.
            let child: (any AccessLease)?
            if UUID(uuidString: containerName) == nil {
                child = nil
            } else {
                do {
                    child = try await appDataLease.childLease(
                        directory: [containerName])
                } catch is CancellationError {
                    cancelled = true
                    break
                } catch {
                    if await appDataLease.isEnded {
                        // Dead root lease: every remaining container
                        // would fail identically. Stop and say so
                        // instead of minting hundreds of limited
                        // entries that look like per-app failures.
                        leaseEnded = true
                        notes.append(NSLocalizedString(
                            "cleaner.note.app_data_lease_ended",
                            comment: ""))
                        // Stage 33: every remaining container
                        // went unchecked, not just this one —
                        // counting one understated the unnamed
                        // limited remainder intent/merged
                        // verdicts report. Excluded rows are
                        // designed skips and stay uncounted,
                        // exactly as reached limited rows are —
                        // except unknown containers, which count
                        // even when excluded (audit R2).
                        limitedCount += deduplicated[
                            instanceIndex...].filter {
                                !$0.isGroupContainer
                                    && ($0.metadataSource
                                            == .directoryName
                                        || (!Self.isOwnBundle(
                                                $0.bundleID)
                                            && !exclusions.isExcluded(
                                                bundleID: $0.bundleID,
                                                instanceID: $0.id,
                                                path: $0
                                                    .dataContainerPath)
                                            && !Self
                                                .mainTargetsExcluded(
                                                    bundleID: $0
                                                        .bundleID,
                                                    instanceID: $0.id,
                                                    containerPath: $0
                                                        .dataContainerPath,
                                                    exclusions:
                                                        exclusions)))
                            }.count
                        checked -= 1
                        break
                    }
                    child = nil
                }
            }
            if let child, let workspace = child as? DirectoryWorkspace {
                // Stage 27: verify a carried identity against the
                // child descriptor, exactly as the custom-target
                // scan does. Filling only a missing identity let a
                // container replaced since enumeration measure as
                // known/selected/completed under the old identity,
                // which clean then had to reject — reclaimable
                // totals claimed bytes no clean could take.
                do {
                    if let st = try await Self
                        .rootIdentityPropagatingCancellation(
                            workspace) {
                        // Stage 29: no carried identity is not
                        // a verified identity either — adopting
                        // the fresh one pairs the old bundle ID
                        // with whatever container now sits at
                        // the path (nil != st, so this covers
                        // both missing and mismatched).
                        if containerIdentity?.device != st.device
                            || containerIdentity?.inode != st.inode {
                            identityMismatch = true
                        }
                        containerIdentity = ContainerFileIdentity(
                            device: st.device, inode: st.inode,
                            mode: st.fileType,
                            canonicalPath:
                                instance.dataContainerPath)
                    } else {
                        // Stage 28: identity unreadable is not
                        // identity verified. A carried identity
                        // was never checked against this child,
                        // so measuring it as known/selected
                        // claimed bytes clean must reject.
                        identityMismatch = true
                    }
                } catch is CancellationError {
                    cancelled = true
                } catch {}
                var seen = Set<FileIdentityKey>()
                let targets: [(relative: String, components: [String])] = [
                    ("Library/Caches", ["Library", "Caches"]),
                    ("tmp", ["tmp"])
                ]
                for target in targets {
                    if cancelled
                        || cancellation?.isCancelled == true {
                        cancelled = true
                        break
                    }
                    let seenBefore = seen
                    let containerPath = instance.dataContainerPath
                    let relative = target.relative
                    let components = target.components
                    let result: MeasureTargetResult
                    if identityMismatch {
                        // Replaced container: do not measure the
                        // new occupant under the old instance.
                        result = MeasureTargetResult(
                            measure: .empty, known: false,
                            snapshot: Self.unknownSnapshot(
                                containerPath: containerPath,
                                relative: relative),
                            seen: seenBefore)
                    } else {
                        do {
                            result = try await workspace.withRootFD(
                                for: .list,
                                capabilityVerified: {
                                    $0.known && !$0.measure.cancelled
                                        && $0.measure.inaccessibleCount == 0
                                }
                            ) { rootFD in
                                Self.measureTargetFD(
                                    rootFD: rootFD,
                                    containerPath: containerPath,
                                    relative: relative,
                                    components: components,
                                    seen: seenBefore,
                                    cancellation: cancellation)
                            }
                            seen = result.seen
                        } catch is CancellationError {
                            cancelled = true
                            result = MeasureTargetResult(
                                measure: .empty, known: false,
                                snapshot: Self.unknownSnapshot(
                                    containerPath: containerPath,
                                    relative: relative),
                                seen: seenBefore)
                        } catch {
                            result = MeasureTargetResult(
                                measure: .empty, known: false,
                                snapshot: Self.unknownSnapshot(
                                    containerPath: containerPath,
                                    relative: relative),
                                seen: seenBefore)
                        }
                    }
                    snapshots.append(result.snapshot)
                    if relative == "tmp" {
                        tempMeasure = result.measure
                        tempKnown = result.known
                    } else {
                        cacheMeasure = result.measure
                        cacheKnown = result.known
                    }
                    if result.measure.cancelled { cancelled = true }
                }
                await child.close()
            } else {
                if let child { await child.close() }
                for relative in ["Library/Caches", "tmp"] {
                    snapshots.append(Self.unknownSnapshot(
                        containerPath: instance.dataContainerPath,
                        relative: relative))
                }
            }
            if cancelled { break }

            duplicates += cacheMeasure.hardLinkDuplicatesSkipped
                + tempMeasure.hardLinkDuplicatesSkipped
            // An existing target whose identity could not be read
            // can never be cleaned (clean re-verifies identity),
            // so it is limited and never selected by default.
            let identityUnknown = snapshots.contains {
                $0.existed && !$0.identityKnown
            }
            // Unknown-identity containers (0.3.7 UUID fallback)
            // are measured and shown, but limited and never
            // selected by default: nobody proved which app
            // this is, so a bulk clean must not take it.
            let limited = containerIdentity == nil
                || identityMismatch || !cacheKnown
                || !tempKnown || identityUnknown
                || instance.metadataSource == .directoryName
            // Excluded rows are designed skips; their limitedness
            // must not poison `completed` (stage 20).
            // Unknown containers count even when excluded:
            // exclusion by UUID must not launder an
            // unidentified container into completed (G1).
            if limited && (!isExcluded
                || instance.metadataSource == .directoryName) {
                limitedCount += 1
            }
            let total = max(
                cacheMeasure.allocatedBytes &+ tempMeasure.allocatedBytes,
                cacheMeasure.logicalBytes &+ tempMeasure.logicalBytes)
            // Allocated caliber of listed rows only, as in
            // the plain scanner (gate stage 2).
            if !limited && !isExcluded,
               total >= minimumDisplayBytes {
                measuredBytes &+= cacheMeasure.allocatedBytes
                    &+ tempMeasure.allocatedBytes
            }
            if total >= minimumDisplayBytes || limited || isExcluded {
                entries.append(CacheScanEntry(
                    // Canonical container suffix, matching the
                    // plain scanner (stage 32): the raw FD path
                    // spelling (/var vs /private/var) minted a
                    // different ID for the same entry, so a
                    // merged rescan across scan routes kept the
                    // stale row beside its replacement.
                    id: "cache:\(instance.id):\(AppPathSafety.canonicalPath(instance.dataContainerPath))",
                    kind: .appCacheAndTemp,
                    instanceID: instance.id,
                    bundleID: instance.bundleID,
                    displayName: instance.displayName,
                    containerPath: instance.dataContainerPath,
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
                    hardLinkDuplicatesSkipped:
                        cacheMeasure.hardLinkDuplicatesSkipped
                        + tempMeasure.hardLinkDuplicatesSkipped,
                    identityVerified:
                        instance.metadataSource != .directoryName))
            }
        }

        if !cancelled {
            onProgress?(CacheOperationProgress(
                stage: .measuringCaches,
                completed: checked, total: measureTotal,
                bytesSoFar: measuredBytes))
        }
        if !cancelled, let crashLogLease {
            // One unknown-depth tree: indeterminate, never
            // folded into the container percentage.
            onProgress?(CacheOperationProgress(
                stage: .scanningCrashLogs))
            let outcome = await Self.crashLogEntryFD(
                lease: crashLogLease, isLeaf: crashLogLeaseIsLeaf,
                exclusions: exclusions,
                cancellation: cancellation)
            if outcome.cancelled { cancelled = true }
            if let crash = outcome.entry {
                entries.append(crash)
                // An excluded crash row is a designed skip:
                // its limitedness must not poison
                // `completed`, exactly like an excluded
                // main row.
                if crash.limited && !crash.excluded {
                    limitedCount += 1
                }
                if crash.excluded { excludedCount += 1 }
            }
        }
        entries.sort {
            if $0.totalAllocatedBytes != $1.totalAllocatedBytes {
                return $0.totalAllocatedBytes > $1.totalAllocatedBytes
            }
            return $0.totalLogicalBytes > $1.totalLogicalBytes
        }
        let reclaimable = Self.withoutCovered(
            entries.filter {
                !$0.excluded && !$0.limited && $0.identityVerified
            })
        return CacheScanReport(
            entries: entries,
            checkedContainers: checked,
            limitedContainers: limitedCount,
            excludedCount: excludedCount,
            totalReclaimableLogicalBytes: reclaimable.reduce(UInt64(0)) {
                $0 &+ $1.totalLogicalBytes
            },
            totalReclaimableAllocatedBytes: reclaimable.reduce(UInt64(0)) {
                $0 &+ $1.totalAllocatedBytes
            },
            totalHardLinkDuplicatesSkipped: duplicates,
            // A dead lease is never a completed scan, even
            // when every remaining container was excluded
            // (audit R2 fake-completed).
            completed: !cancelled && !leaseEnded
                && limitedCount == 0,
            cancelled: cancelled,
            hasUnscannedScope: leaseEnded,
            notes: notes,
            scannedAt: scannedAt)
    }

    private static func unknownSnapshot(
        containerPath: String, relative: String
    ) -> CacheTargetSnapshot {
        CacheTargetSnapshot(
            path: containerPath + "/" + relative,
            relativePath: relative,
            existed: false, identityKnown: false,
            device: 0, inode: 0, fileTypeMode: 0)
    }

    /// Resolves the CrashReporter directory lease from a leaf lease
    /// or a Library-ancestor lease. Leaf-ness comes from the
    /// caller's explicit flag (the grant's leaf field), with a
    /// normalized path comparison only as a fallback for leases
    /// handed over without the flag. The returned lease must be
    /// closed by the caller when `owns` is true — explicitly, on
    /// every path, never via a fire-and-forget task.
    private static func resolveCrashLogLease(
        lease: any AccessLease, isLeaf: Bool
    ) async throws -> (lease: any AccessLease, owns: Bool) {
        let normalized = lease.workspaceRootURL.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let leafPath = AppCrashLogLocation.directoryPath
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if isLeaf || normalized == leafPath {
            return (lease, false)
        }
        let child = try await lease.childLease(
            directory: ["Logs", "CrashReporter"])
        return (child, true)
    }

    /// Scan-side mirror of clean's crash-target exclusion,
    /// as in the plain crash scan: a protected prefix at
    /// or above the CrashReporter directory
    /// (`isExcluded(path:)`) or inside it
    /// (`containsProtectedPath`, purging would delete the
    /// protected subtree) excludes the entry here, not
    /// only when cleanFD re-checks it — otherwise the row
    /// scans as selectable/reclaimable and only fails at
    /// delete time.
    private static func crashLogExcluded(
        exclusions: CacheExclusionPolicy
    ) -> Bool {
        exclusions.isExcluded(
            bundleID: nil, instanceID: nil,
            path: AppCrashLogLocation.directoryPath)
            || exclusions.containsProtectedPath(
                under: AppCrashLogLocation.directoryPath)
    }

    private static func limitedCrashLogEntry(
        excluded: Bool
    ) -> CacheScanEntry {
        CacheScanEntry(
            id: "crash-logs",
            kind: .crashLogs,
            instanceID: nil,
            bundleID: nil,
            displayName: NSLocalizedString(
                            "cleaner.entry.crash", comment: ""),
            containerPath: AppCrashLogLocation.directoryPath,
            containerIdentity: nil,
            targetSnapshots: [CacheTargetSnapshot(
                path: AppCrashLogLocation.directoryPath,
                relativePath: nil,
                existed: true, identityKnown: false,
                device: 0, inode: 0, fileTypeMode: 0)],
            cacheLogicalBytes: 0,
            cacheAllocatedBytes: 0,
            tempLogicalBytes: 0,
            tempAllocatedBytes: 0,
            cacheKnown: false,
            tempKnown: true,
            limited: true,
            excluded: excluded,
            selectedByDefault: false,
            hardLinkDuplicatesSkipped: 0)
    }

    /// CrashReporter entry under its lease (leaf or Library
    /// ancestor). Identity snapshot lets clean re-verify by fstat.
    /// A lease that cannot be walked yields a limited entry, not
    /// silence; cancellation is reported, not swallowed.
    /// `exclusions` defaults empty only for callers with no
    /// policy in hand; production scan routes pass theirs.
    static func crashLogEntryFD(
        lease: any AccessLease,
        isLeaf: Bool = false,
        exclusions: CacheExclusionPolicy = CacheExclusionPolicy(),
        cancellation: AppCancellationToken? = nil
    ) async -> CrashLogFDOutcome {
        let excluded = crashLogExcluded(exclusions: exclusions)
        if cancellation?.isCancelled == true {
            return CrashLogFDOutcome(entry: nil, cancelled: true)
        }
        let dirLease: any AccessLease
        let owns: Bool
        do {
            (dirLease, owns) = try await resolveCrashLogLease(
                lease: lease, isLeaf: isLeaf)
        } catch is CancellationError {
            return CrashLogFDOutcome(entry: nil, cancelled: true)
        } catch {
            return CrashLogFDOutcome(
                entry: limitedCrashLogEntry(excluded: excluded),
                cancelled: false)
        }
        let outcome = await crashLogEntryFD(
            resolvedLease: dirLease, excluded: excluded,
            cancellation: cancellation)
        if owns { await dirLease.close() }
        return outcome
    }

    private static func crashLogEntryFD(
        resolvedLease dirLease: any AccessLease,
        excluded: Bool,
        cancellation: AppCancellationToken?
    ) async -> CrashLogFDOutcome {
        guard let workspace = dirLease as? DirectoryWorkspace else {
            return CrashLogFDOutcome(
                entry: limitedCrashLogEntry(excluded: excluded),
                cancelled: false)
        }
        let identity: PosixStat?
        do {
            identity = try await rootIdentityPropagatingCancellation(
                workspace)
        } catch is CancellationError {
            return CrashLogFDOutcome(entry: nil, cancelled: true)
        } catch { identity = nil }
        guard let identity else {
            return CrashLogFDOutcome(
                entry: limitedCrashLogEntry(excluded: excluded),
                cancelled: false)
        }
        let measure: TreeMeasurement
        do {
            measure = try await workspace.withRootFD(
                for: .list,
                capabilityVerified: {
                    !$0.cancelled && $0.inaccessibleCount == 0
                }
            ) { rootFD in
                var seen = Set<FileIdentityKey>()
                return HardLinkDeduplicatingWalker.measureTreeFD(
                    rootFD: rootFD,
                    displayPath: AppCrashLogLocation.directoryPath,
                    seenIdentities: &seen,
                    cancellation: cancellation)
            }
        } catch is CancellationError {
            return CrashLogFDOutcome(entry: nil, cancelled: true)
        } catch {
            return CrashLogFDOutcome(
                entry: limitedCrashLogEntry(excluded: excluded),
                cancelled: false)
        }
        if measure.cancelled || cancellation?.isCancelled == true {
            return CrashLogFDOutcome(entry: nil, cancelled: true)
        }
        let limited = measure.inaccessibleCount > 0
        guard measure.allocatedBytes > 0 || measure.logicalBytes > 0
                || limited else {
            return CrashLogFDOutcome(entry: nil, cancelled: false)
        }
        return CrashLogFDOutcome(
            entry: CacheScanEntry(
                id: "crash-logs",
                kind: .crashLogs,
                instanceID: nil,
                bundleID: nil,
                displayName: NSLocalizedString(
                    "cleaner.entry.crash", comment: ""),
                containerPath: AppCrashLogLocation.directoryPath,
                containerIdentity: ContainerFileIdentity(
                    device: identity.device, inode: identity.inode,
                    mode: identity.fileType,
                    canonicalPath: AppCrashLogLocation.directoryPath),
                targetSnapshots: [CacheTargetSnapshot(
                    path: AppCrashLogLocation.directoryPath,
                    relativePath: nil,
                    existed: true, identityKnown: true,
                    device: identity.device, inode: identity.inode,
                    fileTypeMode: identity.fileType)],
                cacheLogicalBytes: measure.logicalBytes,
                cacheAllocatedBytes: measure.allocatedBytes,
                tempLogicalBytes: 0,
                tempAllocatedBytes: 0,
                cacheKnown: !limited,
                tempKnown: true,
                limited: limited,
                excluded: excluded,
                selectedByDefault: !limited && !excluded,
                hardLinkDuplicatesSkipped:
                    measure.hardLinkDuplicatesSkipped),
            cancelled: false)
    }

    private static func measureTargetFD(
        rootFD: Int32,
        containerPath: String,
        relative: String,
        components: [String],
        seen: Set<FileIdentityKey>,
        cancellation: AppCancellationToken?
    ) -> MeasureTargetResult {
        var seen = seen
        let path = containerPath + "/" + relative
        let fd = HardLinkDeduplicatingWalker.openRelativeDirectory(
            rootFD: rootFD, components: components)
        guard fd >= 0 else {
            let code = errno
            // Missing cache/tmp is a known-empty target, not a
            // limited one; permission failure is limited.
            // ENOTDIR is ambiguous: an intermediate component
            // being a file means the target is truly absent,
            // but the final component existing as a regular
            // file/fifo is a present target this directory
            // measure cannot read — calling it known-empty
            // reported a fake zero (and a cleanable entry)
            // while the file sat there. Probe the final
            // component by descriptor to tell them apart.
            var known = code == ENOENT
            var existed = false
            var identityKnown = known
            var device: UInt64 = 0
            var inode: UInt64 = 0
            var fileTypeMode: UInt32 = 0
            if code == ENOTDIR, let last = components.last {
                let parentFD = HardLinkDeduplicatingWalker
                    .openRelativeDirectory(
                        rootFD: rootFD,
                        components: Array(components.dropLast()))
                if parentFD >= 0 {
                    switch PosixStat.fstatat(
                        dirFD: parentFD, name: last) {
                    case .success(let st):
                        existed = true
                        identityKnown = true
                        device = st.device
                        inode = st.inode
                        fileTypeMode = st.fileType
                    case .failure(let err):
                        known = err.posixErrno == ENOENT
                        identityKnown = known
                    }
                    Darwin.close(parentFD)
                } else if errno == ENOENT || errno == ENOTDIR {
                    known = true
                    identityKnown = true
                }
            }
            return MeasureTargetResult(
                measure: .empty, known: known,
                snapshot: CacheTargetSnapshot(
                    path: path, relativePath: relative,
                    existed: existed, identityKnown: identityKnown,
                    device: device, inode: inode,
                    fileTypeMode: fileTypeMode),
                seen: seen)
        }
        defer { Darwin.close(fd) }
        var snapshot = CacheTargetSnapshot(
            path: path, relativePath: relative,
            existed: true, identityKnown: false,
            device: 0, inode: 0, fileTypeMode: 0)
        if case .success(let st) = PosixStat.fstat(fd: fd) {
            snapshot = CacheTargetSnapshot(
                path: path, relativePath: relative,
                existed: true, identityKnown: true,
                device: st.device, inode: st.inode,
                fileTypeMode: st.fileType)
        }
        let measure = HardLinkDeduplicatingWalker.measureTreeFD(
            rootFD: fd, displayPath: path,
            seenIdentities: &seen, cancellation: cancellation)
        // Unknown identity means clean can never re-verify this
        // target: not known, however clean the measure looked.
        let known = measure.inaccessibleCount == 0
            && snapshot.identityKnown
        return MeasureTargetResult(
            measure: measure, known: known,
            snapshot: snapshot, seen: seen)
    }

    /// Measures one custom target (directory or regular file)
    /// below a container descriptor.
    private static func measureCustomTargetFD(
        rootFD: Int32,
        containerPath: String,
        custom: CacheCustomTarget,
        seen: Set<FileIdentityKey>,
        cancellation: AppCancellationToken?
    ) -> MeasureTargetResult {
        let components = custom.relativePath
            .split(separator: "/").map(String.init)
        if !custom.isFile {
            return measureTargetFD(
                rootFD: rootFD, containerPath: containerPath,
                relative: custom.relativePath, components: components,
                seen: seen, cancellation: cancellation)
        }
        var seen = seen
        let path = containerPath + "/" + custom.relativePath
        guard let fileName = components.last else {
            return MeasureTargetResult(
                measure: .empty, known: false,
                snapshot: unknownSnapshot(
                    containerPath: containerPath,
                    relative: custom.relativePath),
                seen: seen)
        }
        let parentFD = HardLinkDeduplicatingWalker.openRelativeDirectory(
            rootFD: rootFD, components: Array(components.dropLast()))
        guard parentFD >= 0 else {
            let code = errno
            let known = code == ENOENT || code == ENOTDIR
            return MeasureTargetResult(
                measure: .empty, known: known,
                snapshot: CacheTargetSnapshot(
                    path: path, relativePath: custom.relativePath,
                    existed: false, identityKnown: known,
                    device: 0, inode: 0, fileTypeMode: 0),
                seen: seen)
        }
        defer { Darwin.close(parentFD) }
        switch PosixStat.fstatat(dirFD: parentFD, name: fileName) {
        case .failure(let err):
            let known = err.posixErrno == ENOENT
            return MeasureTargetResult(
                measure: .empty, known: known,
                snapshot: CacheTargetSnapshot(
                    path: path, relativePath: custom.relativePath,
                    existed: false, identityKnown: known,
                    device: 0, inode: 0, fileTypeMode: 0),
                seen: seen)
        case .success(let st):
            let snapshot = CacheTargetSnapshot(
                path: path, relativePath: custom.relativePath,
                existed: true, identityKnown: true,
                device: st.device, inode: st.inode,
                fileTypeMode: st.fileType)
            guard st.isRegular else {
                return MeasureTargetResult(
                    measure: .empty, known: false,
                    snapshot: snapshot, seen: seen)
            }
            var logical = st.logicalSize
            var allocated = st.allocatedBytes
            var duplicates = 0
            if seen.contains(st.identityKey) {
                logical = 0
                allocated = 0
                duplicates = 1
            } else {
                seen.insert(st.identityKey)
            }
            return MeasureTargetResult(
                measure: TreeMeasurement(
                    logicalBytes: logical, allocatedBytes: allocated,
                    fileCount: 1, directoryCount: 0, symlinkCount: 0,
                    hardLinkDuplicatesSkipped: duplicates,
                    inaccessibleCount: 0, cancelled: false),
                known: true, snapshot: snapshot, seen: seen)
        }
    }

    /// Custom targets under the root lease, merged with the
    /// built-in FD scan by the caller. Custom targets must never
    /// push the whole scan back to the plain-path scanner, which
    /// cannot enumerate containers under a consumed extension.
    func scanCustomTargetsFD(
        appDataLease: any AccessLease,
        instances: [AppInstance],
        customTargets: [CacheCustomTarget],
        exclusions: CacheExclusionPolicy,
        noteUnmatchedTargets: Bool = true,
        cancellation: AppCancellationToken? = nil,
        onProgress: CacheProgressCallback? = nil
    ) async -> CustomScanFDResult {
        var entries: [CacheScanEntry] = []
        var limitedCount = 0
        var duplicates = 0
        var cancelled = cancellation?.isCancelled == true
        var incomplete = false
        var notes: [String] = []
        var matchedTargets = 0

        // Bundle IDs are case-insensitive in practice
        // (stage 30/31 exclusion/own-bundle rule): a
        // case-variant configured target is the same
        // target, not an unmatched one the scan then
        // reports completed over (stage 33). Container
        // spelling likewise compares case-folded.
        func matchingTargets(
            for instance: AppInstance
        ) -> [CacheCustomTarget] {
            customTargets.filter { target in
                if let targetInstanceID = target.instanceID {
                    // Case-folded (stage 43, see plain scan).
                    return targetInstanceID.lowercased()
                        == instance.id.lowercased()
                }
                return target.bundleID.lowercased()
                    == instance.bundleID.lowercased()
                    && AppPathSafety.canonicalPath(
                        target.containerPath).lowercased()
                        == AppPathSafety.canonicalPath(
                            instance.dataContainerPath).lowercased()
            }
        }
        let deduplicated = Self.deduplicatedInstances(instances)
            .filter { !$0.isGroupContainer }
        // Only containers with a matching custom target are
        // work; counting all 419 would fake the total.
        let customTotal = deduplicated.filter {
            !matchingTargets(for: $0).isEmpty
        }.count
        var customDone = 0
        onProgress?(CacheOperationProgress(
            stage: .scanningCustomTargets,
            completed: 0, total: customTotal))
        for (instanceIndex, instance) in deduplicated.enumerated() {
            if cancellation?.isCancelled == true {
                cancelled = true
                break
            }
            let rawMatching = matchingTargets(for: instance)
            guard !rawMatching.isEmpty else { continue }
            onProgress?(CacheOperationProgress(
                stage: .scanningCustomTargets,
                completed: customDone, total: customTotal,
                currentLabel: instance.displayName))
            customDone += 1
            matchedTargets += rawMatching.count
            let matching = Self.deduplicatedCustomTargets(rawMatching)
            let containerName = (instance.dataContainerPath as NSString)
                .lastPathComponent
            let isExcluded = Self.isOwnBundle(instance.bundleID)
                || exclusions.isExcluded(
                    bundleID: instance.bundleID,
                    instanceID: instance.id,
                    path: instance.dataContainerPath)

            let child: (any AccessLease)?
            if UUID(uuidString: containerName) == nil {
                child = nil
            } else {
                do {
                    child = try await appDataLease.childLease(
                        directory: [containerName])
                } catch is CancellationError {
                    cancelled = true
                    break
                } catch {
                    if await appDataLease.isEnded {
                        // Dead root lease: every remaining
                        // container fails identically; stop
                        // instead of minting limited entries.
                        // Partial, never completed: this and
                        // every later custom target went
                        // unchecked, so the merged report must
                        // not cache as a full scan.
                        incomplete = true
                        notes.append(NSLocalizedString(
                            "cleaner.note.app_data_lease_ended",
                            comment: ""))
                        // Stage 33: count every unchecked
                        // custom row (this and later
                        // containers), like scanFD's dead-lease
                        // remainder; excluded rows stay
                        // uncounted as designed skips.
                        // Gate stage 4: unknown
                        // (.directoryName) containers are the
                        // exception — the service always runs
                        // scanFD over the same instances first
                        // (and skips this scan when it
                        // cancelled), and scanFD already counts
                        // each unknown container exactly once,
                        // as a limited row or in its own
                        // dead-lease remainder. Counting it
                        // again here double-counted one
                        // container, and with no custom row in
                        // entries hiddenLimitedCount could not
                        // back the duplicate out. The scan
                        // stays incomplete above either way.
                        for remaining in deduplicated[
                            instanceIndex...] {
                            let remainingExcluded =
                                Self.isOwnBundle(remaining.bundleID)
                                || exclusions.isExcluded(
                                    bundleID: remaining.bundleID,
                                    instanceID: remaining.id,
                                    path: remaining.dataContainerPath)
                            for target in Self
                                .deduplicatedCustomTargets(
                                    matchingTargets(for: remaining))
                            where remaining.metadataSource
                                    != .directoryName
                                && !remainingExcluded
                                && !exclusions.isExcluded(
                                    bundleID: remaining.bundleID,
                                    instanceID: remaining.id,
                                    path: remaining
                                        .dataContainerPath
                                        + "/"
                                        + target.relativePath)
                                && !exclusions
                                    .containsProtectedPath(
                                        under: remaining
                                            .dataContainerPath
                                            + "/"
                                            + target.relativePath) {
                                limitedCount += 1
                            }
                        }
                        break
                    }
                    child = nil
                }
            }
            var containerIdentity = instance.dataIdentity
            var identityMismatch = false
            if let child, let workspace = child as? DirectoryWorkspace {
                do {
                    if let st = try await Self
                        .rootIdentityPropagatingCancellation(workspace) {
                        // Stage 29: no carried identity is not
                        // a verified identity either — adopting
                        // the fresh one pairs the old bundle ID
                        // with whatever container now sits at
                        // the path (nil != st, so this covers
                        // both missing and mismatched).
                        if containerIdentity?.device != st.device
                            || containerIdentity?.inode != st.inode {
                            identityMismatch = true
                        }
                        containerIdentity = ContainerFileIdentity(
                            device: st.device, inode: st.inode,
                            mode: st.fileType,
                            canonicalPath: instance.dataContainerPath)
                    } else {
                        // Stage 28: see scanFD — unreadable
                        // identity never verifies a carried one.
                        identityMismatch = true
                    }
                } catch is CancellationError {
                    cancelled = true
                } catch {}
            }
            if cancelled {
                if let child { await child.close() }
                break
            }
            for custom in matching {
                if cancellation?.isCancelled == true {
                    cancelled = true
                    break
                }
                guard AppPathSafety.isValidCustomCacheRelativePath(
                        custom.relativePath),
                      AppPathSafety.customCacheOverlap(
                        relative: custom.relativePath, others: []) == nil
                else {
                    // Stage 29: skipped-invalid is unchecked,
                    // never a completed scan (plain scan
                    // matches via its completed flag).
                    incomplete = true
                    notes.append(String(
                        format: NSLocalizedString(
                            "cleaner.note.custom_target_skipped_invalid_format",
                            comment: ""),
                        custom.relativePath, instance.bundleID))
                    continue
                }
                let customExcluded = isExcluded
                    || exclusions.isExcluded(
                        bundleID: instance.bundleID,
                        instanceID: instance.id,
                        path: instance.dataContainerPath + "/"
                            + custom.relativePath)
                    || exclusions.containsProtectedPath(
                        under: instance.dataContainerPath + "/"
                            + custom.relativePath)
                var result: MeasureTargetResult?
                if let child,
                   let workspace = child as? DirectoryWorkspace,
                   !identityMismatch {
                    let containerPath = instance.dataContainerPath
                    do {
                        result = try await workspace.withRootFD(
                            for: .list,
                            capabilityVerified: {
                                $0.known && !$0.measure.cancelled
                                    && $0.measure.inaccessibleCount == 0
                            }
                        ) { rootFD in
                            Self.measureCustomTargetFD(
                                rootFD: rootFD,
                                containerPath: containerPath,
                                custom: custom,
                                seen: [],
                                cancellation: cancellation)
                        }
                    } catch is CancellationError {
                        cancelled = true
                    } catch {
                        result = nil
                    }
                }
                if cancelled { break }
                let measured = result ?? MeasureTargetResult(
                    measure: .empty, known: false,
                    snapshot: Self.unknownSnapshot(
                        containerPath: instance.dataContainerPath,
                        relative: custom.relativePath),
                    seen: [])
                if measured.measure.cancelled {
                    cancelled = true
                    break
                }
                duplicates +=
                    measured.measure.hardLinkDuplicatesSkipped
                let limited = containerIdentity == nil
                    || identityMismatch || !measured.known
                    || instance.metadataSource == .directoryName
                if limited && (!customExcluded
                    || instance.metadataSource == .directoryName) {
                    limitedCount += 1
                }
                entries.append(CacheScanEntry(
                    // Kind + canonical container, matching the
                    // plain scanner (stage 32, see scanFD).
                    id: "custom-\(custom.isFile ? "file" : "dir"):\(instance.id):\(AppPathSafety.canonicalPath(instance.dataContainerPath)):\(custom.relativePath)",
                    kind: custom.isFile ? .customFile : .customDirectory,
                    instanceID: instance.id,
                    bundleID: instance.bundleID,
                    displayName: instance.displayName,
                    containerPath: instance.dataContainerPath,
                    containerIdentity: containerIdentity,
                    targetSnapshots: [measured.snapshot],
                    cacheLogicalBytes: measured.measure.logicalBytes,
                    cacheAllocatedBytes: measured.measure.allocatedBytes,
                    tempLogicalBytes: 0,
                    tempAllocatedBytes: 0,
                    cacheKnown: measured.known,
                    tempKnown: true,
                    limited: limited,
                    excluded: customExcluded,
                    selectedByDefault: custom.autoSelect
                        && !limited && !customExcluded,
                    customRelativePath: custom.relativePath,
                    customIsFile: custom.isFile,
                    customAutoSelect: custom.autoSelect,
                    hardLinkDuplicatesSkipped:
                        measured.measure.hardLinkDuplicatesSkipped,
                    identityVerified:
                        instance.metadataSource != .directoryName))
            }
            if let child { await child.close() }
            if cancelled { break }
        }
        // A scoped rescan legitimately leaves targets for
        // deselected containers unmatched; only a full scan
        // reports them.
        if !cancelled, !incomplete, noteUnmatchedTargets,
           matchedTargets < customTargets.count {
            notes.append(String(
                format: NSLocalizedString(
                    "cleaner.note.custom_targets_unmatched_format",
                    comment: ""),
                Int64(customTargets.count - matchedTargets)))
        }
        if !cancelled && !incomplete {
            onProgress?(CacheOperationProgress(
                stage: .scanningCustomTargets,
                completed: customTotal, total: customTotal))
        }
        return CustomScanFDResult(
            entries: entries, limitedCount: limitedCount,
            duplicates: duplicates,
            cancelled: cancelled, incomplete: incomplete,
            notes: notes)
    }
}

extension CacheScanner {
    /// Structured crash-log clean outcome: cancellation and a
    /// missing lease are never disguised as an invalid entry.
    private enum CrashCleanOutcome {
        case cleaned
        case cancelled
        /// Entry itself is not cleanable (limited, identity
        /// changed); the failure reason was already recorded.
        case skippedInvalid
        /// Clean was attempted/unavailable and failed; the failure
        /// reason was already recorded.
        case failed
    }

    private struct FileDeleteOutcome: Sendable {
        let logicalBytes: UInt64
        let allocatedBytes: UInt64
        let deletedItems: Int
    }

    /// Cleans selected entries under the root lease, re-verifying
    /// container + target identity by fstat before purging.
    /// `appDataLease` may be nil when only the crash-log lease was
    /// granted: crash entries still clean by descriptor, app/custom
    /// entries fail honestly instead of falling back to plain
    /// paths the extension may not cover.
    func cleanFD(
        appDataLease: (any AccessLease)?,
        crashLogLease: (any AccessLease)? = nil,
        crashLogLeaseIsLeaf: Bool = false,
        entries: [CacheScanEntry],
        exclusions: CacheExclusionPolicy,
        // Default empty, never "no check": a custom entry whose
        // target is not in this list was removed after the scan
        // (or never configured) and must not delete.
        activeCustomTargets: [CacheCustomTarget] = [],
        cancellation: AppCancellationToken? = nil,
        scannedAt: Date? = nil,
        onProgress: CacheProgressCallback? = nil
    ) async -> CacheCleanResult {
        var deletedLogical: UInt64 = 0
        var deletedAllocated: UInt64 = 0
        var deletedItems = 0
        var cleanedIDs: [String] = []
        var skippedExcluded: [String] = []
        var skippedInvalid: [String] = []
        var failures: [CacheCleanFailure] = []
        var remaining: [String: UInt64] = [:]
        var cancelled = cancellation?.isCancelled == true

        onProgress?(CacheOperationProgress(
            stage: .cleaningEntries,
            completed: 0, total: entries.count, bytesSoFar: 0))
        for (entryIndex, entry) in entries.enumerated() {
            if cancellation?.isCancelled == true {
                cancelled = true
                break
            }
            onProgress?(CacheOperationProgress(
                stage: .cleaningEntries,
                completed: entryIndex, total: entries.count,
                currentLabel: entry.displayName,
                bytesSoFar: deletedAllocated))
            // Exclusions re-checked at container AND target level:
            // scan excludes a custom target by its subpath
            // (container + relative), so clean must too — checking
            // only the container let an excluded custom target
            // delete through a forged/stale entry.
            let targetExcluded = entry.targetSnapshots.contains {
                exclusions.isExcluded(
                    bundleID: entry.bundleID,
                    instanceID: entry.instanceID,
                    path: $0.path)
                    // Reverse direction, same as plain clean: a
                    // protected prefix under the snapshot would
                    // be purged with its contents.
                    || exclusions.containsProtectedPath(under: $0.path)
            } || entry.customRelativePath.map { rel in
                let customPath = entry.containerPath.map { $0 + "/" + rel }
                return exclusions.isExcluded(
                    bundleID: entry.bundleID,
                    instanceID: entry.instanceID,
                    path: customPath)
                    || (customPath.map {
                        exclusions.containsProtectedPath(under: $0)
                    } ?? false)
            } ?? false
            if entry.excluded
                || Self.isOwnBundle(entry.bundleID)
                || targetExcluded
                || exclusions.isExcluded(
                    bundleID: entry.bundleID,
                    instanceID: entry.instanceID,
                    path: entry.containerPath) {
                skippedExcluded.append(entry.id)
                continue
            }
            if entry.kind == .crashLogs {
                guard let crashLogLease else {
                    failures.append(CacheCleanFailure(
                        entryID: entry.id,
                        path: AppCrashLogLocation.directoryPath,
                        reason: NSLocalizedString("cleaner.failure.crash_log_lease_unavailable", comment: "")))
                    continue
                }
                let outcome = await cleanCrashLogsFD(
                    lease: crashLogLease, isLeaf: crashLogLeaseIsLeaf,
                    entry: entry,
                    cancellation: cancellation, scannedAt: scannedAt,
                    deletedLogical: &deletedLogical,
                    deletedAllocated: &deletedAllocated,
                    deletedItems: &deletedItems,
                    failures: &failures, remaining: &remaining)
                switch outcome {
                case .cleaned:
                    cleanedIDs.append(entry.id)
                case .cancelled:
                    cancelled = true
                case .skippedInvalid:
                    skippedInvalid.append(entry.id)
                case .failed:
                    break
                }
                if cancelled { break }
                continue
            }
            // Empty target list is invalid, never cleaned: the
            // per-target loop and the re-measure would both run
            // zero times and report cleaned + remaining 0 for an
            // entry that named nothing (plain clean rejects it
            // via its count checks).
            guard !entry.limited, entry.identityVerified,
                  !entry.targetSnapshots.isEmpty,
                  entry.kind == .appCacheAndTemp
                    || entry.kind == .customDirectory
                    || entry.kind == .customFile,
                  let containerPath = entry.containerPath,
                  let expected = entry.containerIdentity
            else {
                skippedInvalid.append(entry.id)
                failures.append(CacheCleanFailure(
                    entryID: entry.id,
                    path: entry.containerPath ?? entry.id,
                    reason: NSLocalizedString("cleaner.failure.limited_access", comment: "")))
                continue
            }
            // Custom entries must still be configured and carry a
            // valid custom relative path; built-in entries are
            // whitelist-checked per target below.
            if entry.kind != .appCacheAndTemp {
                guard let customRel = entry.customRelativePath,
                      AppPathSafety.isValidCustomCacheRelativePath(
                        customRel),
                      AppPathSafety.customCacheOverlap(
                        relative: customRel, others: []) == nil,
                      entry.targetSnapshots.count == 1,
                      entry.targetSnapshots[0].relativePath == customRel,
                      // Snapshot path must name the same target
                      // the descriptor walk will purge: a forged
                      // path evaded the target-level exclusion
                      // check above, which keys off snapshot.path.
                      entry.targetSnapshots[0].path
                          == containerPath + "/" + customRel
                else {
                    skippedInvalid.append(entry.id)
                    failures.append(CacheCleanFailure(
                        entryID: entry.id, path: containerPath,
                        reason: NSLocalizedString("cleaner.failure.custom_target_invalid", comment: "")))
                    continue
                }
                if !activeCustomTargets.contains(where: { target in
                       target.bundleID.lowercased()
                           == entry.bundleID?.lowercased()
                           && target.relativePath.lowercased()
                               == customRel.lowercased()
                           && target.isFile
                               == (entry.kind == .customFile)
                           && (target.instanceID == nil
                               || target.instanceID?.lowercased()
                                   == entry.instanceID?.lowercased())
                           && AppPathSafety.canonicalPath(
                               target.containerPath).lowercased()
                               == AppPathSafety.canonicalPath(
                                   containerPath).lowercased()
                   }) {
                    skippedInvalid.append(entry.id)
                    failures.append(CacheCleanFailure(
                        entryID: entry.id, path: containerPath,
                        reason: String(
                            format: NSLocalizedString(
                                "cleaner.failure.custom_target_removed_format",
                                comment: ""),
                            customRel)))
                    continue
                }
            }
            let containerName = (containerPath as NSString)
                .lastPathComponent
            guard UUID(uuidString: containerName) != nil else {
                skippedInvalid.append(entry.id)
                failures.append(CacheCleanFailure(
                    entryID: entry.id, path: containerPath,
                    reason: NSLocalizedString("cleaner.failure.container_not_uuid", comment: "")))
                continue
            }
            guard let appDataLease else {
                failures.append(CacheCleanFailure(
                    entryID: entry.id, path: containerPath,
                    reason: NSLocalizedString("cleaner.failure.app_data_lease_unavailable", comment: "")))
                continue
            }
            let child: any AccessLease
            do {
                child = try await appDataLease.childLease(
                    directory: [containerName])
            } catch is CancellationError {
                cancelled = true
                break
            } catch {
                failures.append(CacheCleanFailure(
                    entryID: entry.id, path: containerPath,
                    reason: error.localizedDescription))
                continue
            }
            guard let workspace = child as? DirectoryWorkspace else {
                await child.close()
                failures.append(CacheCleanFailure(
                    entryID: entry.id, path: containerPath,
                    reason: NSLocalizedString("cleaner.failure.lease_no_descriptor_access", comment: "")))
                continue
            }
            var entryFailed = false
            var structuralInvalid = false
            // Structural completeness, mirroring plain clean's
            // whitelist: an app entry naming only tmp (or tmp
            // twice, or carrying a customRelativePath) must not
            // report cleaned while Library/Caches was never
            // touched. Per-target cleaning still proceeds for
            // the allowed snapshots; the entry just cannot read
            // as cleaned.
            if entry.kind == .appCacheAndTemp,
               entry.customRelativePath != nil
                   || entry.targetSnapshots.count != 2
                   || Set(entry.targetSnapshots.compactMap(
                       \.relativePath))
                       != Set(AppPathSafety.builtInCacheRelatives) {
                entryFailed = true
                structuralInvalid = true
                failures.append(CacheCleanFailure(
                    entryID: entry.id, path: containerPath,
                    reason: NSLocalizedString("cleaner.failure.target_not_cleanable", comment: "")))
            }
            var identityVerified = false
            do {
                let identity = try await workspace.rootIdentity()
                guard identity.isDirectory,
                      identity.device == expected.device,
                      identity.inode == expected.inode
                else {
                    throw AppEngineError.targetChangedSinceScan(
                        containerPath)
                }
                identityVerified = true
            } catch is CancellationError {
                cancelled = true
            } catch {
                entryFailed = true
                failures.append(CacheCleanFailure(
                    entryID: entry.id, path: containerPath,
                    reason: error.localizedDescription))
            }
            if identityVerified {
                var processedRelatives = Set<String>()
                for snapshot in entry.targetSnapshots {
                    if cancellation?.isCancelled == true {
                        cancelled = true
                        break
                    }
                    // Built-in targets are whitelist-only; a
                    // snapshot naming anything else (Documents,
                    // Library/Preferences, ../...) is refused
                    // without touching it, and the remaining
                    // targets still clean.
                    let relative = snapshot.relativePath
                    let allowed: Bool
                    if entry.kind == .appCacheAndTemp {
                        allowed = relative == "Library/Caches"
                            || relative == "tmp"
                    } else {
                        allowed = relative == entry.customRelativePath
                    }
                    // Snapshot path must name the target the
                    // descriptor walk purges (container +
                    // relative): a forged path evaded the
                    // target-level exclusion check, which keys
                    // off snapshot.path, while the walk deleted
                    // by relative path.
                    let pathMatches = relative.map {
                        snapshot.path == containerPath + "/" + $0
                    } ?? false
                    guard let relative, allowed, pathMatches,
                          snapshot.identityKnown || !snapshot.existed
                    else {
                        entryFailed = true
                        failures.append(CacheCleanFailure(
                            entryID: entry.id, path: snapshot.path,
                            reason: allowed && pathMatches
                                ? NSLocalizedString(
                                    "cleaner.failure.target_identity_unknown",
                                    comment: "")
                                : NSLocalizedString(
                                    "cleaner.failure.target_not_cleanable",
                                    comment: "")))
                        continue
                    }
                    // Duplicate snapshot of an already-processed
                    // target: structural failure recorded above;
                    // purging/measuring it again would double
                    // count.
                    guard processedRelatives.insert(relative).inserted
                    else { continue }
                    if !snapshot.existed {
                        // Missing at scan time: if it appeared
                        // since, it is not what the user reviewed
                        // — keep it and fail the entry, exactly
                        // like the plain-path validator. Skipping
                        // it silently reported the entry cleaned
                        // (and remaining zero) while the new
                        // target sat untouched.
                        do {
                            let appeared = try await workspace
                                .withRootFD(for: .list) { rootFD in
                                    Self.targetExistsFD(
                                        rootFD: rootFD,
                                        relative: relative)
                                }
                            if appeared != false {
                                entryFailed = true
                                failures.append(CacheCleanFailure(
                                    entryID: entry.id,
                                    path: snapshot.path,
                                    reason: AppEngineError
                                        .targetChangedSinceScan(
                                            snapshot.path)
                                        .localizedDescription))
                            }
                        } catch is CancellationError {
                            cancelled = true
                            break
                        } catch {
                            entryFailed = true
                            failures.append(CacheCleanFailure(
                                entryID: entry.id,
                                path: snapshot.path,
                                reason: error.localizedDescription))
                        }
                        continue
                    }
                    // Per-target catch: one target throwing must
                    // not skip the other (Caches failing used to
                    // skip tmp entirely).
                    do {
                        if entry.kind == .customFile {
                            let outcome = try await workspace
                                .withRootFD(
                                    for: .delete,
                                    capabilityVerified: {
                                        $0.deletedItems > 0
                                    }
                                ) { rootFD in
                                    try Self.deleteCustomFileFD(
                                        rootFD: rootFD,
                                        relative: relative,
                                        snapshot: snapshot,
                                        skipModifiedAfter: scannedAt)
                                }
                            deletedLogical &+= outcome.logicalBytes
                            deletedAllocated &+= outcome.allocatedBytes
                            deletedItems += outcome.deletedItems
                        } else {
                            let components = relative
                                .split(separator: "/").map(String.init)
                            let outcome = try await workspace
                                .withRootFD(
                                    for: .delete,
                                    capabilityVerified: {
                                        $0.deletedItems > 0
                                            && $0.failedPaths.isEmpty
                                    }
                                ) { rootFD in
                                    let fd = HardLinkDeduplicatingWalker
                                        .openRelativeDirectory(
                                            rootFD: rootFD,
                                            components: components)
                                    guard fd >= 0 else {
                                        let code = errno
                                        if code == ENOENT {
                                            return SafeTreeOperations
                                                .PurgeOutcome(
                                                    deletedLogicalBytes: 0,
                                                    deletedAllocatedBytes: 0,
                                                    deletedItems: 0,
                                                    failedPaths: [],
                                                    cancelled: false)
                                        }
                                        throw AppEngineError.ioFailed(
                                            String(
                                                format: NSLocalizedString(
                                                    "cleaner.failure.cannot_open_format",
                                                    comment: ""),
                                                snapshot.path,
                                                String(cString:
                                                    strerror(code))))
                                    }
                                    defer { Darwin.close(fd) }
                                    return try SafeTreeOperations
                                        .purgeDirectoryContentsFD(
                                            rootFD: fd,
                                            displayPath: snapshot.path,
                                            expectedDevice:
                                                snapshot.device,
                                            expectedInode:
                                                snapshot.inode,
                                            // Purge root is the
                                            // target itself, never
                                            // a container root:
                                            // protecting the
                                            // metadata name would
                                            // keep a same-named
                                            // cache file and still
                                            // report cleaned.
                                            protectedTopLevel: [],
                                            cancellation: cancellation,
                                            skipModifiedAfter: scannedAt)
                                }
                            deletedLogical &+=
                                outcome.deletedLogicalBytes
                            deletedAllocated &+=
                                outcome.deletedAllocatedBytes
                            deletedItems += outcome.deletedItems
                            if outcome.skippedNewerItems > 0 {
                                // Kept by design (modified after
                                // the scan), but the entry is not
                                // cleaned and must not read as one.
                                entryFailed = true
                                failures.append(
                                    Self.skippedNewerFailure(
                                        entryID: entry.id,
                                        path: snapshot.path,
                                        count: outcome
                                            .skippedNewerItems))
                            }
                            if !outcome.failedPaths.isEmpty {
                                entryFailed = true
                                for failed in outcome.failedPaths {
                                    failures.append(CacheCleanFailure(
                                        entryID: entry.id,
                                        path: failed,
                                        reason: NSLocalizedString("cleaner.failure.failed_to_remove_item", comment: "")))
                                }
                            }
                            if outcome.cancelled { cancelled = true }
                        }
                    } catch is CancellationError {
                        cancelled = true
                        break
                    } catch {
                        entryFailed = true
                        failures.append(CacheCleanFailure(
                            entryID: entry.id, path: snapshot.path,
                            reason: error.localizedDescription))
                    }
                    if cancelled { break }
                }
            }
            // Remaining size by fd re-measure, recorded only when
            // the container identity was verified, the clean was
            // not cancelled, and every existing target measured
            // known. Anything else would report a fake zero.
            if identityVerified, !cancelled {
                var seen = Set<FileIdentityKey>()
                var remainingBytes: UInt64 = 0
                // Structurally incomplete entry: a target was
                // never named, so no residual total was verified.
                var remeasureKnown = !structuralInvalid
                // All snapshots, not only scan-time-existing
                // ones: a target that appeared after the scan
                // is residual too, and excluding it would
                // report a remaining size it never measured.
                var remeasuredRelatives = Set<String>()
                for snapshot in entry.targetSnapshots {
                    guard let relative = snapshot.relativePath,
                          entry.kind == .appCacheAndTemp
                            ? relative == "Library/Caches"
                                || relative == "tmp"
                            : relative == entry.customRelativePath,
                          snapshot.path
                              == containerPath + "/" + relative
                    else {
                        remeasureKnown = false
                        continue
                    }
                    // Duplicate snapshot: already measured once;
                    // counting it again would double the
                    // residual (structural failure above already
                    // keeps the entry from reading cleaned).
                    guard remeasuredRelatives.insert(relative)
                        .inserted else { continue }
                    let seenBefore = seen
                    let measured: MeasureTargetResult?
                    do {
                        if entry.kind == .customFile
                            || entry.kind == .customDirectory {
                            let custom = CacheCustomTarget(
                                bundleID: entry.bundleID ?? "",
                                appName: entry.displayName,
                                containerPath: containerPath,
                                relativePath: relative,
                                isFile: entry.kind == .customFile)
                            measured = try await workspace.withRootFD(
                                for: .list,
                                capabilityVerified: {
                                    $0.known && !$0.measure.cancelled
                                        && $0.measure.inaccessibleCount == 0
                                }
                            ) { rootFD in
                                Self.measureCustomTargetFD(
                                    rootFD: rootFD,
                                    containerPath: containerPath,
                                    custom: custom,
                                    seen: seenBefore,
                                    cancellation: cancellation)
                            }
                        } else {
                            let components = relative
                                .split(separator: "/").map(String.init)
                            measured = try await workspace.withRootFD(
                                for: .list,
                                capabilityVerified: {
                                    $0.known && !$0.measure.cancelled
                                        && $0.measure.inaccessibleCount == 0
                                }
                            ) { rootFD in
                                Self.measureTargetFD(
                                    rootFD: rootFD,
                                    containerPath: containerPath,
                                    relative: relative,
                                    components: components,
                                    seen: seenBefore,
                                    cancellation: cancellation)
                            }
                        }
                    } catch is CancellationError {
                        cancelled = true
                        measured = nil
                    } catch {
                        measured = nil
                    }
                    if measured?.measure.cancelled == true {
                        // Same rule as plain clean (stage 19):
                        // cancellation during the re-measure
                        // must not leave the entry cleaned and
                        // the result uncancelled.
                        cancelled = true
                        remeasureKnown = false
                        break
                    }
                    guard let measured, measured.known
                    else {
                        remeasureKnown = false
                        continue
                    }
                    seen = measured.seen
                    remainingBytes &+= measured.measure.allocatedBytes
                }
                if remeasureKnown, !cancelled {
                    remaining[entry.id] = remainingBytes
                }
            }
            await child.close()
            if !entryFailed && !cancelled {
                cleanedIDs.append(entry.id)
            }
            if cancelled { break }
        }
        if !cancelled {
            onProgress?(CacheOperationProgress(
                stage: .cleaningEntries,
                completed: entries.count, total: entries.count,
                bytesSoFar: deletedAllocated))
        }
        return CacheCleanResult(
            deletedLogicalBytes: deletedLogical,
            deletedAllocatedBytes: deletedAllocated,
            deletedItemCount: deletedItems,
            cleanedEntryIDs: cleanedIDs,
            skippedExcludedIDs: skippedExcluded,
            skippedInvalidIDs: skippedInvalid,
            failures: failures,
            remainingAllocatedBytesByEntry: remaining,
            cancelled: cancelled)
    }

    /// Existence probe by descriptor for a target that was
    /// missing at scan time. `nil` = could not tell (permission
    /// failure, invalid component); callers must not read that
    /// as still-missing.
    private static func targetExistsFD(
        rootFD: Int32, relative: String
    ) -> Bool? {
        let components = relative.split(separator: "/").map(String.init)
        guard let last = components.last,
              HardLinkDeduplicatingWalker
                .isValidRelativeComponent(last)
        else { return nil }
        let parentFD = HardLinkDeduplicatingWalker
            .openRelativeDirectory(
                rootFD: rootFD,
                components: Array(components.dropLast()))
        guard parentFD >= 0 else {
            let code = errno
            return code == ENOENT || code == ENOTDIR ? false : nil
        }
        defer { Darwin.close(parentFD) }
        switch PosixStat.fstatat(dirFD: parentFD, name: last) {
        case .success:
            return true
        case .failure(let err):
            return err.posixErrno == ENOENT
                || err.posixErrno == ENOTDIR ? false : nil
        }
    }

    /// Deletes one custom regular file by descriptor, identity-
    /// checked against the scan snapshot before unlinking.
    private static func deleteCustomFileFD(
        rootFD: Int32,
        relative: String,
        snapshot: CacheTargetSnapshot,
        skipModifiedAfter: Date? = nil
    ) throws -> FileDeleteOutcome {
        let components = relative.split(separator: "/").map(String.init)
        guard let fileName = components.last,
              HardLinkDeduplicatingWalker
                .isValidRelativeComponent(fileName)
        else {
            throw AppEngineError.invalidCustomCacheTarget(relative)
        }
        let parentFD = HardLinkDeduplicatingWalker.openRelativeDirectory(
            rootFD: rootFD, components: Array(components.dropLast()))
        guard parentFD >= 0 else {
            let code = errno
            if code == ENOENT {
                return FileDeleteOutcome(
                    logicalBytes: 0, allocatedBytes: 0, deletedItems: 0)
            }
            throw AppEngineError.ioFailed(
                String(
                    format: NSLocalizedString(
                        "cleaner.failure.cannot_open_parent_format",
                        comment: ""),
                    snapshot.path,
                    String(cString: strerror(code))))
        }
        defer { Darwin.close(parentFD) }
        // Shared with plain clean: identity/mtime verification,
        // nlink-drop proof, and the unreadable/EMFILE name-
        // unlink fallback live in one place (stage 19).
        let outcome = try deleteCustomFile(
            parentFD: parentFD, fileName: fileName,
            snapshot: snapshot,
            skipModifiedAfter: skipModifiedAfter)
        return FileDeleteOutcome(
            logicalBytes: outcome.logical,
            allocatedBytes: outcome.allocated,
            deletedItems: outcome.count)
    }

    private func cleanCrashLogsFD(
        lease: any AccessLease,
        isLeaf: Bool,
        entry: CacheScanEntry,
        cancellation: AppCancellationToken?,
        scannedAt: Date?,
        deletedLogical: inout UInt64,
        deletedAllocated: inout UInt64,
        deletedItems: inout Int,
        failures: inout [CacheCleanFailure],
        remaining: inout [String: UInt64]
    ) async -> CrashCleanOutcome {
        if cancellation?.isCancelled == true { return .cancelled }
        guard !entry.limited, entry.identityVerified,
              entry.customRelativePath == nil,
              entry.containerPath == nil
                  || entry.containerPath
                      == AppCrashLogLocation.directoryPath,
              entry.targetSnapshots.count == 1,
              let expected = entry.containerIdentity,
              let snapshot = entry.targetSnapshots.first,
              snapshot.relativePath == nil,
              snapshot.path == AppCrashLogLocation.directoryPath,
              snapshot.identityKnown,
              snapshot.device == expected.device,
              snapshot.inode == expected.inode
        else {
            failures.append(CacheCleanFailure(
                entryID: entry.id,
                path: AppCrashLogLocation.directoryPath,
                reason: NSLocalizedString("cleaner.failure.limited_access", comment: "")))
            return .skippedInvalid
        }
        let dirLease: any AccessLease
        let owns: Bool
        do {
            (dirLease, owns) = try await Self.resolveCrashLogLease(
                lease: lease, isLeaf: isLeaf)
        } catch is CancellationError {
            return .cancelled
        } catch {
            failures.append(CacheCleanFailure(
                entryID: entry.id,
                path: AppCrashLogLocation.directoryPath,
                reason: error.localizedDescription))
            return .failed
        }
        let outcome = await cleanCrashLogsFD(
            resolvedLease: dirLease, entry: entry,
            expected: expected, snapshot: snapshot,
            cancellation: cancellation, scannedAt: scannedAt,
            deletedLogical: &deletedLogical,
            deletedAllocated: &deletedAllocated,
            deletedItems: &deletedItems,
            failures: &failures, remaining: &remaining)
        if owns { await dirLease.close() }
        return outcome
    }

    private func cleanCrashLogsFD(
        resolvedLease dirLease: any AccessLease,
        entry: CacheScanEntry,
        expected: ContainerFileIdentity,
        snapshot: CacheTargetSnapshot,
        cancellation: AppCancellationToken?,
        scannedAt: Date?,
        deletedLogical: inout UInt64,
        deletedAllocated: inout UInt64,
        deletedItems: inout Int,
        failures: inout [CacheCleanFailure],
        remaining: inout [String: UInt64]
    ) async -> CrashCleanOutcome {
        guard let workspace = dirLease as? DirectoryWorkspace else {
            failures.append(CacheCleanFailure(
                entryID: entry.id,
                path: AppCrashLogLocation.directoryPath,
                reason: NSLocalizedString("cleaner.failure.lease_no_descriptor_access", comment: "")))
            return .failed
        }
        let identity: PosixStat
        do {
            identity = try await workspace.rootIdentity()
        } catch is CancellationError {
            return .cancelled
        } catch {
            failures.append(CacheCleanFailure(
                entryID: entry.id,
                path: AppCrashLogLocation.directoryPath,
                reason: error.localizedDescription))
            return .failed
        }
        guard identity.device == expected.device,
              identity.inode == expected.inode
        else {
            failures.append(CacheCleanFailure(
                entryID: entry.id,
                path: AppCrashLogLocation.directoryPath,
                reason: AppEngineError.targetChangedSinceScan(
                    AppCrashLogLocation.directoryPath
                ).localizedDescription))
            return .skippedInvalid
        }
        if cancellation?.isCancelled == true { return .cancelled }
        let outcome: SafeTreeOperations.PurgeOutcome
        do {
            outcome = try await workspace.withRootFD(
                for: .delete,
                capabilityVerified: {
                    $0.deletedItems > 0 && $0.failedPaths.isEmpty
                }
            ) { rootFD in
                try SafeTreeOperations.purgeDirectoryContentsFD(
                    rootFD: rootFD,
                    displayPath: AppCrashLogLocation.directoryPath,
                    expectedDevice: snapshot.device,
                    expectedInode: snapshot.inode,
                    protectedTopLevel: [],
                    cancellation: cancellation,
                    skipModifiedAfter: scannedAt)
            }
        } catch is CancellationError {
            return .cancelled
        } catch {
            failures.append(CacheCleanFailure(
                entryID: entry.id,
                path: AppCrashLogLocation.directoryPath,
                reason: error.localizedDescription))
            return .failed
        }
        deletedLogical &+= outcome.deletedLogicalBytes
        deletedAllocated &+= outcome.deletedAllocatedBytes
        deletedItems += outcome.deletedItems
        if outcome.skippedNewerItems > 0 {
            failures.append(Self.skippedNewerFailure(
                entryID: entry.id,
                path: AppCrashLogLocation.directoryPath,
                count: outcome.skippedNewerItems))
        }
        for failed in outcome.failedPaths {
            failures.append(CacheCleanFailure(
                entryID: entry.id, path: failed,
                reason: NSLocalizedString("cleaner.failure.failed_to_remove_item", comment: "")))
        }
        if outcome.cancelled
            || cancellation?.isCancelled == true {
            // No re-measure after cancel: a partial walk would
            // report a remaining size that was never verified.
            return .cancelled
        }
        let measure: TreeMeasurement?
        do {
            measure = try await workspace.withRootFD(
                for: .list,
                capabilityVerified: {
                    !$0.cancelled && $0.inaccessibleCount == 0
                }
            ) { rootFD in
                var seen = Set<FileIdentityKey>()
                return HardLinkDeduplicatingWalker.measureTreeFD(
                    rootFD: rootFD,
                    displayPath: AppCrashLogLocation.directoryPath,
                    seenIdentities: &seen,
                    cancellation: cancellation)
            }
        } catch is CancellationError {
            return .cancelled
        } catch { measure = nil }
        if measure?.cancelled == true
            || cancellation?.isCancelled == true {
            // Cancelled during the re-measure: no remaining
            // size was verified and the entry is not cleaned
            // (stage 19, same rule as the other paths).
            return .cancelled
        }
        if let measure, measure.inaccessibleCount == 0 {
            remaining[entry.id] = measure.allocatedBytes
        }
        return outcome.failedPaths.isEmpty
            && outcome.skippedNewerItems == 0 ? .cleaned : .failed
    }
}
