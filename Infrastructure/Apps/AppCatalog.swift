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

        if let cached = cachedSnapshot,
           discover,
           !force,
           now.timeIntervalSince(lastDiscoveredAt) < discoveryCoalesceWindow {
            return cached
        }

        let instances = try resolver.resolveAllInstances(
            includeExtensions: includeExtensions,
            includeGroups: includeGroups,
            cancellation: cancellation
        )
        let backedUpBundles = discoverBackedUpIdentifiers()
        var entries: [AppCatalogEntry] = []
        entries.reserveCapacity(instances.count)

        var complete = true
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
                hasBackup: backedUpBundles.contains(instance.bundleID) || backedUpBundles.contains(instance.id),
                generation: generation,
                observedAt: now
            ))
        }

        // Retain previously known entries when a scan ends partially (GestaltX SharedApplicationInventory).
        if !complete, let previous = cachedSnapshot {
            let seenIDs = Set(entries.map(\.id))
            let remainingBudget = max(0, Self.maxEntries - entries.count)
            let retained = previous.entries.filter { !seenIDs.contains($0.id) }.prefix(remainingBudget)
            entries.append(contentsOf: retained)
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
            return cachedSnapshot ?? AppCatalogSnapshot(deviceID: deviceID, complete: false, entries: [])
        }

        cachedSnapshot = next
        lastCheckedAt = now
        if discover {
            lastDiscoveredAt = now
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
        let matching = current.entries.map(\.instance).filter { $0.bundleID == bundleID }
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
        let path = storageURL.path
        guard case .success(let st) = PosixStat.lstat(path: path),
              st.isRegular,
              st.logicalSize <= UInt64(Self.maxInventoryFileBytes) else {
            return nil
        }
        guard let data = try? Data(contentsOf: storageURL, options: .uncached),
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

    private func discoverBackedUpIdentifiers() -> Set<String> {
        guard let backupRootURL else { return [] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: backupRootURL.path)) ?? []
        return Set(names.filter { !$0.hasPrefix(".") })
    }

    private static func isValidSnapshot(_ snapshot: AppCatalogSnapshot) -> Bool {
        guard snapshot.entries.count <= maxEntries else { return false }
        let uniqueIDs = Set(snapshot.entries.map(\.id))
        guard uniqueIDs.count == snapshot.entries.count else { return false }
        return snapshot.entries.allSatisfy { entry in
            AppPathSafety.isValidBundleID(entry.instance.bundleID)
                && entry.instance.displayName.utf8.count <= 1024
                && entry.generation.utf8.count <= 8192
                && entry.instance.dataContainerPath.utf8.count <= 4096
        }
    }
}
