import Darwin
import Foundation

/// Shared application catalog with verified persistence, coalesced discovery,
/// partial-scan entry retention (GestaltX `SharedApplicationInventory.swift`),
/// and bounded icon memory cache (WQFiles `WQIconMemory`).
public actor AppCatalog {
    public static let maxInventoryFileBytes = 4 * 1024 * 1024
    public static let maxEntries = 2048

    private let resolver: InstanceResolver
    private let storageURL: URL
    private let backupRootURL: URL?
    private let deviceID: String
    private let staleThreshold: TimeInterval
    private let discoveryCoalesceWindow: TimeInterval
    public let iconCache: AppIconMemoryCache

    private var loadedFromDisk = false
    private var cachedSnapshot: AppCatalogSnapshot?
    private var lastCheckedAt: Date = .distantPast
    private var lastDiscoveredAt: Date = .distantPast
    /// Parameters the cached snapshot was discovered with
    /// (stage 40): the coalesce window returned it for a
    /// different request too, so a groups/extensions/sizes
    /// request inside one second of a plain one read a
    /// complete snapshot that never enumerated them.
    private var lastDiscoveryKey: String?

    public init(
        resolver: InstanceResolver,
        storageURL: URL,
        backupRootURL: URL? = nil,
        deviceID: String = "local-device",
        staleThreshold: TimeInterval = 10.0,
        discoveryCoalesceWindow: TimeInterval = 1.0,
        iconCache: AppIconMemoryCache = AppIconMemoryCache()
    ) {
        self.resolver = resolver
        self.storageURL = storageURL
        self.backupRootURL = backupRootURL
        self.deviceID = deviceID
        self.staleThreshold = staleThreshold
        self.discoveryCoalesceWindow = discoveryCoalesceWindow
        self.iconCache = iconCache
    }

    public func invalidate() {
        lastCheckedAt = .distantPast
        lastDiscoveredAt = .distantPast
    }

    /// Loads or refreshes the shared application catalog.
    /// - Parameters:
    ///   - discover: When `false`, returns cached snapshot if available (setting `refreshNeeded` if stale).
    ///   - measureSizes: When `true`, measures real hard-link-deduplicated container sizes.
    ///   - includeExtensions: Whether to include PluginKitPlugin containers.
    ///   - includeGroups: Whether to include standalone App Group containers.
    ///   - force: Bypasses the 1-second foreground discovery coalesce window.
    public func snapshot(
        discover: Bool = true,
        measureSizes: Bool = false,
        includeExtensions: Bool = false,
        includeGroups: Bool = false,
        force: Bool = false,
        cancellation: AppCancellationToken? = nil
    ) throws -> AppCatalogSnapshot {
        if !loadedFromDisk {
            loadedFromDisk = true
            cachedSnapshot = loadValidatedSnapshotFromDisk()
        }

        let now = Date()
        if var cached = cachedSnapshot, !discover {
            cached.refreshNeeded = now.timeIntervalSince(lastCheckedAt) > staleThreshold
            return cached
        }

        let discoveryKey = "\(measureSizes)|\(includeExtensions)"
            + "|\(includeGroups)"
        if let cached = cachedSnapshot,
           discover,
           !force,
           lastDiscoveryKey == discoveryKey,
           now.timeIntervalSince(lastDiscoveredAt) < discoveryCoalesceWindow {
            return cached
        }

        // Stage 39: completeness must reflect enumeration,
        // not just the measure loop. Identity-unreadable
        // containers and unchecked LiveContainer guests were
        // omitted by the resolver while the snapshot still
        // read complete, so a uniqueness/not-found verdict
        // over it (Shortcuts backup/restore) was a guess.
        let discovery = try resolver
            .resolveAllInstancesWithDiagnostics(
                includeExtensions: includeExtensions,
                includeGroups: includeGroups,
                cancellation: cancellation
            )
        let instances = discovery.instances
        let backedUpNames = discoverBackedUpIdentifiers()
        var entries: [AppCatalogEntry] = []
        entries.reserveCapacity(instances.count)

        var complete = discovery.identityUnreadable == 0
            && discovery.liveContainerGuestsUnreadable == 0
        for instance in instances {
            if cancellation?.isCancelled == true {
                complete = false
                break
            }
            var logical: UInt64 = 0
            var allocated: UInt64 = 0
            var sizeKnown = false
            if measureSizes {
                var seen = Set<FileIdentityKey>()
                let measurement = HardLinkDeduplicatingWalker.measureTree(
                    at: instance.dataContainerPath,
                    seenIdentities: &seen,
                    cancellation: cancellation
                )
                if measurement.cancelled {
                    complete = false
                    break
                }
                logical = measurement.logicalBytes
                allocated = measurement.allocatedBytes
                sizeKnown = measurement.inaccessibleCount == 0
            }
            let generation: String
            if let id = instance.dataIdentity {
                generation = "\(id.device):\(id.inode)"
            } else {
                generation = ""
            }
            entries.append(AppCatalogEntry(
                instance: instance,
                logicalSizeBytes: logical,
                allocatedSizeBytes: allocated,
                sizeKnown: sizeKnown,
                hasBackup: hasBackup(
                    instance: instance,
                    backedUpNames: backedUpNames),
                generation: generation,
                observedAt: now
            ))
        }

        // Retain previously known entries when a scan ends partially (GestaltX SharedApplicationInventory).
        if !complete, let previous = cachedSnapshot {
            // Folded (stage 45): instance IDs embed
            // bundle/path case, so a previous row spelling
            // the same container differently is that
            // container, not a second retained entry.
            let seenIDs = Set(entries.map { $0.id.lowercased() })
            let remainingBudget = max(0, Self.maxEntries - entries.count)
            let retained = previous.entries.filter {
                !seenIDs.contains($0.id.lowercased())
            }.prefix(remainingBudget)
            entries.append(contentsOf: retained)
        }

        // Truncation is incompleteness too (stage 39): a
        // snapshot that dropped entries past the cap must
        // not read complete.
        if entries.count > Self.maxEntries {
            complete = false
        }
        entries.sort { lhs, rhs in
            if lhs.allocatedSizeBytes != rhs.allocatedSizeBytes {
                return lhs.allocatedSizeBytes > rhs.allocatedSizeBytes
            }
            let nameOrder = lhs.instance.displayName.localizedCaseInsensitiveCompare(rhs.instance.displayName)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.id < rhs.id
        }

        let next = AppCatalogSnapshot(
            schemaVersion: 1,
            deviceID: deviceID,
            complete: complete,
            entries: Array(entries.prefix(Self.maxEntries)),
            containerGeneration: "\(instances.count)-\(Int(now.timeIntervalSince1970))",
            refreshedAt: now,
            refreshNeeded: false
        )

        guard Self.isValidSnapshot(next) else {
            // Stage 40: never answer a fresh discovery with
            // the stale cached snapshot — it can read complete
            // while the fresh enumeration just proved itself
            // invalid (duplicate IDs, oversized fields), and a
            // uniqueness verdict over it is a guess. The fresh
            // entries stand, marked incomplete, uncached.
            return AppCatalogSnapshot(
                schemaVersion: next.schemaVersion,
                deviceID: next.deviceID,
                complete: false,
                entries: next.entries,
                containerGeneration: next.containerGeneration,
                refreshedAt: next.refreshedAt,
                refreshNeeded: true)
        }

        cachedSnapshot = next
        lastCheckedAt = now
        // Stage 43: an incomplete discovery must not arm the
        // coalesce window — a retry inside one second replayed
        // the partial snapshot instead of re-enumerating.
        if discover, complete {
            lastDiscoveredAt = now
            lastDiscoveryKey = discoveryKey
        }
        try? persistSnapshot(next)
        return next
    }

    public func search(
        query: String,
        originFilter: OriginFilter = .all,
        onlyBackedUp: Bool = false
    ) throws -> [AppCatalogEntry] {
        let current = try snapshot(discover: cachedSnapshot == nil)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return current.entries.filter { entry in
            switch originFilter {
            case .all:
                break
            case .nativeOnly:
                if entry.instance.origin.isLiveContainer { return false }
            case .liveContainerOnly:
                if !entry.instance.origin.isLiveContainer { return false }
            }
            if onlyBackedUp && !entry.hasBackup {
                return false
            }
            if trimmed.isEmpty { return true }
            return entry.instance.displayName.lowercased().contains(trimmed)
                || entry.instance.bundleID.lowercased().contains(trimmed)
                || (entry.instance.origin.liveContainerName?.lowercased().contains(trimmed) ?? false)
        }
    }

    public func instances(forBundleID bundleID: String) throws -> [AppInstance] {
        let current = try snapshot(discover: cachedSnapshot == nil)
        let matching = current.entries.map(\.instance).filter {
            $0.bundleID.lowercased() == bundleID.lowercased()
        }
        if !matching.isEmpty {
            return matching
        }
        return try resolver.resolveInstances(forBundleID: bundleID)
    }

    public enum OriginFilter: Sendable, Hashable {
        case all
        case nativeOnly
        case liveContainerOnly
    }

    // MARK: - Persistence & Validation (GestaltX SharedApplicationInventory)

    private func loadValidatedSnapshotFromDisk() -> AppCatalogSnapshot? {
        // Stage 43: bounded read on the descriptor, like
        // catalogDisplayNames (stage 31) — the lstat size
        // check alone was not a bound on the read that
        // followed it, and a fifo swap must not block open.
        let fd = storageURL.path.withCString {
            Darwin.open(
                $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        guard case .success(let st) = PosixStat.fstat(fd: fd),
              st.isRegular else {
            return nil
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while data.count <= Self.maxInventoryFileBytes {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(
                    fd, $0.baseAddress,
                    min($0.count,
                        Self.maxInventoryFileBytes + 1 - data.count))
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count <= Self.maxInventoryFileBytes,
              let saved = try? PropertyListDecoder().decode(AppCatalogSnapshot.self, from: data),
              saved.schemaVersion == 1,
              saved.deviceID == deviceID,
              Self.isValidSnapshot(saved) else {
            return nil
        }
        return saved
    }

    private func persistSnapshot(_ snapshot: AppCatalogSnapshot) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(snapshot)
        guard data.count <= Self.maxInventoryFileBytes else { return }
        _ = try DurableFileWriter.writeAtomically(data, to: storageURL)
    }

    /// Top-level backup-root names, case-folded. Backups live
    /// in isolated directories (`native-<bundle>-<hash>` /
    /// `lc-<bundle>-<hash>`), never in a directory named by
    /// bundle or instance ID, so matching those spellings
    /// against the names (stage 39) made `hasBackup` false
    /// for every real backup.
    private func discoverBackedUpIdentifiers() -> Set<String> {
        guard let backupRootURL else { return [] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: backupRootURL.path)) ?? []
        return Set(names.filter { !$0.hasPrefix(".") }
            .map { $0.lowercased() })
    }

    private func hasBackup(
        instance: AppInstance, backedUpNames: Set<String>
    ) -> Bool {
        // No bundle/instance-ID shortcut (stage 41): backups
        // never live in a directory named by bundle or
        // instance ID (see discoverBackedUpIdentifiers), so a
        // stray folder with that name read as hasBackup while
        // history listed nothing — the fake-success shape
        // stage 40 closed for the isolated directory.
        guard let backupRootURL else { return false }
        let isolated = BackupImporter.isolatedBackupDirectory(
            root: backupRootURL, instance: instance)
        guard backedUpNames.contains(
            isolated.lastPathComponent.lowercased())
        else { return false }
        // An isolated directory left empty (or holding only
        // an incomplete staging folder) by a failed backup
        // is not a backup — and neither is a stray file, a
        // backup folder whose manifest is gone (stage 40),
        // or one whose manifest merely exists but does not
        // validate (stage 42: corrupt JSON, wrong bundle/
        // instance, incomplete, invalid parts — history
        // drops all of those, so existence alone read as
        // hasBackup while history listed nothing). Content
        // hashes are not re-verified here; that proof stays
        // with history/restore (see BackupImporter).
        let children = (try? FileManager.default
            .contentsOfDirectory(atPath: isolated.path)) ?? []
        let importer = BackupImporter()
        return children.contains { child in
            guard !child.hasPrefix(".") else { return false }
            let childURL = isolated.appendingPathComponent(child)
            return (try? importer.loadAndValidateNativeManifest(
                at: childURL,
                expectedBundleID: instance.bundleID,
                expectedInstanceID: instance.id,
                verifyContentHashes: false)) != nil
        }
    }

    private static func isValidSnapshot(_ snapshot: AppCatalogSnapshot) -> Bool {
        guard snapshot.entries.count <= maxEntries else { return false }
        let uniqueIDs = Set(
            snapshot.entries.map { $0.id.lowercased() })
        guard uniqueIDs.count == snapshot.entries.count else { return false }
        return snapshot.entries.allSatisfy { entry in
            AppPathSafety.isValidBundleID(entry.instance.bundleID)
                && entry.instance.displayName.utf8.count <= 1024
                && entry.generation.utf8.count <= 8192
                && entry.instance.dataContainerPath.utf8.count <= 4096
        }
    }
}
