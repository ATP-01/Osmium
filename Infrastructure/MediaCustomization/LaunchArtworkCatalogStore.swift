// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX LaunchArtworkCatalog.swift (GPL-3.0-only).
import Foundation

public enum LaunchArtworkAppOrder {
    public static func before(_ left: LaunchArtworkApp, _ right: LaunchArtworkApp) -> Bool {
        let a = left.byteCount > 0 ? left.byteCount : Int64.max
        let b = right.byteCount > 0 ? right.byteCount : Int64.max
        if a != b { return a < b }
        let order = left.name.localizedStandardCompare(right.name)
        return order == .orderedSame ? left.id < right.id : order == .orderedAscending
    }

    public static func upsert(_ app: LaunchArtworkApp, in rows: inout [LaunchArtworkApp]) {
        if let existing = rows.firstIndex(where: { $0.id == app.id }) {
            rows.remove(at: existing)
        }
        var low = 0
        var high = rows.count
        while low < high {
            let middle = (low + high) / 2
            if before(rows[middle], app) {
                low = middle + 1
            } else {
                high = middle
            }
        }
        rows.insert(app, at: low)
    }
}

public actor LaunchArtworkCatalogStore {
    public struct Backend: Sendable {
        public let inventory: @Sendable (Bool) -> LaunchArtworkInventory
        public let verify: @Sendable (LaunchArtworkCandidate) -> LaunchArtworkAvailability

        public init(
            inventory: @escaping @Sendable (Bool) -> LaunchArtworkInventory,
            verify: @escaping @Sendable (LaunchArtworkCandidate) -> LaunchArtworkAvailability
        ) {
            self.inventory = inventory
            self.verify = verify
        }
    }

    private struct Entry: Codable {
        var app: LaunchArtworkApp
        let generation: String
        let available: Bool
        let checked: Date
    }

    private struct Cache: Codable {
        let version: Int
        let device: String
        var entries: [String: Entry]
        var roster: String?
        var containerGeneration: String?
        var discoveryDate: Date?
    }

    private static let cacheVersion = 4

    private let storageDirectory: URL
    private let deviceID: String
    private let backend: Backend

    private var entries: [String: Entry] = [:]
    private var loaded = false
    private var dirty = 0
    private var roster = ""
    private var containerGeneration = ""
    private var discoveryDate = Date.distantPast

    public init(storageDirectory: URL, deviceID: String, backend: Backend) {
        self.storageDirectory = storageDirectory.standardizedFileURL
        self.deviceID = deviceID
        self.backend = backend
    }

    private var indexURL: URL {
        storageDirectory.appendingPathComponent("Index.plist")
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard !deviceID.isEmpty,
              let values = try? indexURL.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey]),
              values.isSymbolicLink != true,
              (values.fileSize ?? Int.max) <= 4 * 1024 * 1024,
              let data = try? Data(contentsOf: indexURL),
              let cache = try? PropertyListDecoder().decode(Cache.self, from: data),
              cache.version == Self.cacheVersion,
              cache.device == deviceID,
              cache.entries.count <= 2048
        else {
            return
        }
        entries = cache.entries.filter {
            $0.key == $0.value.app.id && LaunchArtworkDirectory.validIdentifier($0.key)
        }
        roster = cache.roster ?? ""
        containerGeneration = cache.containerGeneration ?? ""
        discoveryDate = cache.discoveryDate ?? .distantPast
    }

    public func cached() -> [LaunchArtworkApp] {
        loadIfNeeded()
        return entries.values
            .filter(\.available)
            .map(\.app)
            .sorted(by: LaunchArtworkAppOrder.before)
    }

    private func saveIfDirty() {
        guard dirty > 0, !deviceID.isEmpty else { return }
        let payload = Cache(
            version: Self.cacheVersion,
            device: deviceID,
            entries: entries,
            roster: roster,
            containerGeneration: containerGeneration,
            discoveryDate: discoveryDate
        )
        do {
            let encoded = try PropertyListEncoder().encode(payload)
            let fm = FileManager()
            try fm.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
            try encoded.write(to: indexURL, options: .atomic)
            let reread = try Data(contentsOf: indexURL, options: .uncached)
            if reread == encoded {
                dirty = 0
            }
        } catch {
            // Keep in-memory catalog usable when storage is unavailable.
        }
    }

    public nonisolated func events(force: Bool = false) -> AsyncStream<LaunchArtworkCatalogEvent> {
        AsyncStream { continuation in
            let worker = Task {
                await self.refresh(force: force, continuation: continuation)
                continuation.finish()
            }
            continuation.onTermination = { _ in worker.cancel() }
        }
    }

    private func refresh(force: Bool, continuation: AsyncStream<LaunchArtworkCatalogEvent>.Continuation) {
        continuation.yield(.snapshot(cached()))
        defer { saveIfDirty() }

        var processed: [String: String] = [:]
        let first = backend.inventory(false)
        let fingerprintSource = first.candidates
            .sorted { $0.app.id < $1.app.id }
            .map { "\($0.app.id)|\($0.generation)|\($0.installed)" }
            .joined(separator: "\n")
        let fingerprint = MediaDigest.sha256Hex(fingerprintSource)

        process(first, force: force, processed: &processed, continuation: continuation)
        guard !Task.isCancelled else { return }

        let rosterChanged = roster != fingerprint
        let containersChanged = !first.containerGeneration.isEmpty && first.containerGeneration != containerGeneration
        let needsPaths = first.candidates.contains { $0.installed && $0.container == nil }
        let unknownDirectoryState = first.containerGeneration.isEmpty && Date().timeIntervalSince(discoveryDate) > 120

        if force || first.refreshNeeded || containersChanged || (rosterChanged && needsPaths) || (!first.complete && unknownDirectoryState) {
            let discovered = backend.inventory(true)
            process(discovered, force: force, processed: &processed, continuation: continuation)
            discoveryDate = Date()
        }
        roster = fingerprint
        containerGeneration = first.containerGeneration
        dirty += 1
    }

    private func process(
        _ inventory: LaunchArtworkInventory,
        force: Bool,
        processed: inout [String: String],
        continuation: AsyncStream<LaunchArtworkCatalogEvent>.Continuation
    ) {
        guard !Task.isCancelled else { return }
        let installed = Set(inventory.candidates.filter(\.installed).map { $0.app.id })
        if inventory.complete {
            for id in Array(entries.keys) where !installed.contains(id) {
                remove(id, continuation: continuation)
            }
        }
        for candidate in inventory.candidates.sorted(by: { LaunchArtworkAppOrder.before($0.app, $1.app) }) {
            if Task.isCancelled { return }
            let id = candidate.app.id
            guard LaunchArtworkDirectory.validIdentifier(id) else { continue }
            if !candidate.installed {
                remove(id, continuation: continuation)
                continue
            }
            if processed[id] == candidate.generation { continue }

            let old = entries[id]
            var app = candidate.app
            if app.name == id, let previous = old?.app.name, previous != id {
                app = LaunchArtworkApp(id: id, name: previous, byteCount: app.byteCount)
            }
            if app.name == id { continue }
            if app.byteCount <= 0, let size = old?.app.byteCount {
                app.byteCount = size
            }

            let same = old?.generation == candidate.generation
            let recentNegative = old.map { !$0.available && Date().timeIntervalSince($0.checked) < 60 } ?? false
            if !force, same, let old, old.available || recentNegative {
                var next = old
                next.app = app
                entries[id] = next
                if next.app != old.app { dirty += 1 }
                if next.available { continuation.yield(.upsert(next.app)) }
                processed[id] = candidate.generation
                continue
            }

            let result = backend.verify(candidate)
            if result.missing {
                remove(id, continuation: continuation)
                processed[id] = candidate.generation
                continue
            }
            if result.retryable {
                if old == nil {
                    entries[id] = Entry(app: app, generation: candidate.generation, available: false, checked: Date())
                    dirty += 1
                    processed[id] = candidate.generation
                }
                continue
            }
            if !result.available, old?.available == true {
                processed[id] = candidate.generation
                continue
            }

            let next = Entry(app: app, generation: candidate.generation, available: result.available, checked: Date())
            entries[id] = next
            dirty += 1
            processed[id] = candidate.generation
            if result.available {
                continuation.yield(.upsert(next.app))
            } else {
                continuation.yield(.remove(id))
            }
            if dirty >= 12 { saveIfDirty() }
        }
    }

    private func remove(_ id: String, continuation: AsyncStream<LaunchArtworkCatalogEvent>.Continuation) {
        if entries.removeValue(forKey: id) != nil {
            dirty += 1
        }
        continuation.yield(.remove(id))
    }
}
