// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX (CapturedSoundStore.swift) for Osmium.

import Foundation

/// Device-bound persistent store of captured notification sound clues.
/// Enforces max 2,048 items and 2 MB file size; never stores raw console lines,
/// notification content, pairing codes, or absolute private container paths.
public actor CapturedSoundStore {
    private struct Cache: Codable {
        let version: Int
        let device: String
        var sounds: [CapturedNotificationSound]
    }

    private static let schemaVersion = 1

    private let storage: URL
    private let device: String
    private let limits: CapturedSoundStoreLimits

    private var sounds: [String: CapturedNotificationSound] = [:]
    private var loaded = false
    private var dirty = false
    private var subscribers: [UUID: AsyncStream<CapturedSoundEvent>.Continuation] = [:]

    public init(storage: URL, device: String, limits: CapturedSoundStoreLimits = CapturedSoundStoreLimits()) {
        self.storage = storage
        self.device = device
        self.limits = limits
    }

    private var indexURL: URL { storage.appendingPathComponent("CapturedSounds.plist") }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard !device.isEmpty,
              let values = try? indexURL.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey]),
              values.isSymbolicLink != true,
              (values.fileSize ?? Int.max) <= limits.maxFileSize,
              let data = try? Data(contentsOf: indexURL),
              let cache = try? PropertyListDecoder().decode(Cache.self, from: data),
              cache.version == Self.schemaVersion,
              cache.device == device
        else {
            return
        }
        for raw in cache.sounds {
            var sound = raw
            sound.filename = sound.cleanFilename
            guard isWellFormed(sound) else { continue }
            sounds[sound.id] = sound
        }
        enforceCapacity()
    }

    private func save() {
        guard dirty, !device.isEmpty else { return }
        let payload = Cache(
            version: Self.schemaVersion,
            device: device,
            sounds: sounds.values.sorted { $0.lastSeen > $1.lastSeen }
        )
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(payload)
            guard data.count <= limits.maxFileSize else { return }
            try AtomicFileIO.writeAtomically(data, to: indexURL)
            dirty = false
        } catch {
            // Retain in-memory entries if disk persistence fails.
        }
    }

    private func isWellFormed(_ sound: CapturedNotificationSound) -> Bool {
        NotificationSoundLogParser.isValidBundleID(sound.bundleID)
            && sound.bundleID.utf8.count <= limits.maxBundleLength
            && sound.filename.utf8.count <= limits.maxFilenameLength
            && (sound.relativeLocation?.utf8.count ?? 0) <= limits.maxLocationLength
            && (sound.origin == .system || !sound.filename.isEmpty)
    }

    @discardableResult
    public func record(_ incoming: [CapturedNotificationSound]) -> [CapturedNotificationSound] {
        loadIfNeeded()
        var changed: [CapturedNotificationSound] = []
        for raw in incoming {
            guard isWellFormed(raw) else { continue }
            var merged = raw
            merged.filename = merged.cleanFilename
            merged.needsReconfirm = nil
            if let existing = sounds[raw.id] {
                merged.lastSeen = max(existing.lastSeen, raw.lastSeen)
                merged.origin = Self.betterOrigin(existing.origin, raw.origin)
                merged.relativeLocation = raw.relativeLocation ?? existing.relativeLocation
                if existing == merged { continue }
            }
            sounds[raw.id] = merged
            changed.append(merged)
        }
        guard !changed.isEmpty else { return [] }
        enforceCapacity()
        dirty = true
        save()
        for sound in changed {
            emit(.upsert(sound))
        }
        return changed
    }

    public func all() -> [CapturedNotificationSound] {
        loadIfNeeded()
        return sounds.values.sorted { $0.lastSeen > $1.lastSeen }
    }

    public func observedBundleIDs() -> Set<String> {
        loadIfNeeded()
        return Set(sounds.values.map(\.bundleID))
    }

    public func sounds(for bundleID: String) -> [CapturedNotificationSound] {
        loadIfNeeded()
        return sounds.values.filter { $0.bundleID == bundleID }.sorted { $0.lastSeen > $1.lastSeen }
    }

    public func remove(id: String) {
        loadIfNeeded()
        guard sounds.removeValue(forKey: id) != nil else { return }
        dirty = true
        save()
        emit(.remove(id))
    }

    public func markNeedsReconfirm(bundleIDs: Set<String>) {
        loadIfNeeded()
        var touched = false
        for (id, var sound) in sounds where bundleIDs.contains(sound.bundleID) {
            if sound.needsReconfirm == true { continue }
            sound.needsReconfirm = true
            sounds[id] = sound
            touched = true
            emit(.upsert(sound))
        }
        if touched {
            dirty = true
            save()
        }
    }

    public func forget(bundleIDs: Set<String>) {
        loadIfNeeded()
        var touched = false
        for (id, sound) in sounds where bundleIDs.contains(sound.bundleID) {
            sounds[id] = nil
            touched = true
            emit(.remove(id))
        }
        if touched {
            dirty = true
            save()
        }
    }

    public nonisolated func events() -> AsyncStream<CapturedSoundEvent> {
        AsyncStream { continuation in
            let token = UUID()
            let task = Task { await self.subscribe(token, continuation) }
            continuation.onTermination = { _ in
                task.cancel()
                Task { await self.unsubscribe(token) }
            }
        }
    }

    private func subscribe(_ token: UUID, _ continuation: AsyncStream<CapturedSoundEvent>.Continuation) {
        loadIfNeeded()
        subscribers[token] = continuation
        continuation.yield(.snapshot(sounds.values.sorted { $0.lastSeen > $1.lastSeen }))
    }

    private func unsubscribe(_ token: UUID) {
        subscribers[token] = nil
    }

    private func emit(_ event: CapturedSoundEvent) {
        for continuation in subscribers.values {
            continuation.yield(event)
        }
    }

    private func enforceCapacity() {
        guard sounds.count > limits.maxCount else { return }
        let overflow = sounds.count - limits.maxCount
        let oldest = sounds.values.sorted { $0.lastSeen < $1.lastSeen }.prefix(overflow)
        for sound in oldest {
            sounds[sound.id] = nil
            emit(.remove(sound.id))
        }
    }

    private static func betterOrigin(
        _ existing: CapturedNotificationSound.Origin,
        _ incoming: CapturedNotificationSound.Origin
    ) -> CapturedNotificationSound.Origin {
        func rank(_ origin: CapturedNotificationSound.Origin) -> Int {
            switch origin {
            case .appData, .appGroup, .bundle: return 3
            case .unknown: return 2
            case .system: return 1
            }
        }
        return rank(incoming) >= rank(existing) ? incoming : existing
    }
}
