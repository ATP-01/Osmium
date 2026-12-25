// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX CapturedSoundStore.swift and NotificationSoundCaptureModel.swift (GPL-3.0-only).
import Foundation

/// Durable, device-bound store for captured notification sounds with live capture
/// session lifecycle management (including strict stop-state gating) and offline
/// log / record import.
public actor CaptureStore: CaptureStoreProtocol {
    private struct Cache: Codable {
        let version: Int
        let device: String
        var sounds: [CapturedNotificationSound]
    }

    private struct ExportEnvelope: Codable {
        let version: Int
        let sounds: [CapturedNotificationSound]
    }

    private static let schemaVersion = 1

    private let storageDirectory: URL
    private let deviceID: String
    private let limits: CaptureStoreLimits
    private let parserOptions: NotificationLogParserOptions
    private let now: @Sendable () -> Date

    private var soundsByID: [String: CapturedNotificationSound] = [:]
    private var loaded = false
    private var dirty = false
    private var sessionState: CaptureSessionState = .idle
    private var activeSessionID: UUID?
    private var liveParser: NotificationSoundLogParser?
    private var subscribers: [UUID: AsyncStream<CapturedSoundEvent>.Continuation] = [:]

    public init(
        storageDirectory: URL,
        deviceID: String,
        limits: CaptureStoreLimits = CaptureStoreLimits(),
        parserOptions: NotificationLogParserOptions = NotificationLogParserOptions(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.storageDirectory = storageDirectory.standardizedFileURL
        self.deviceID = deviceID
        self.limits = limits
        self.parserOptions = parserOptions
        self.now = now
    }

    private var indexURL: URL {
        storageDirectory.appendingPathComponent("CapturedSounds.plist")
    }

    // MARK: - Session Lifecycle & Live Ingestion

    public func state() async -> CaptureSessionState {
        sessionState
    }

    @discardableResult
    public func startSession() async -> UUID {
        loadIfNeeded()
        let newSessionID = UUID()
        activeSessionID = newSessionID
        liveParser = NotificationSoundLogParser(now: now, options: parserOptions)
        setState(.connecting)
        return newSessionID
    }

    public func stopSession() async {
        loadIfNeeded()
        if let parser = liveParser {
            let flushed = parser.finish()
            if !flushed.isEmpty {
                _ = applyRecord(flushed)
            }
            parser.reset()
        }
        liveParser = nil
        activeSessionID = nil
        setState(.stopped)
    }

    public func failSession(_ message: String) async {
        loadIfNeeded()
        if let parser = liveParser {
            let flushed = parser.finish()
            if !flushed.isEmpty {
                _ = applyRecord(flushed)
            }
            parser.reset()
        }
        liveParser = nil
        activeSessionID = nil
        setState(.failed(message))
    }

    @discardableResult
    public func ingestLiveLine(_ line: String, sessionID: UUID) async -> [CapturedNotificationSound] {
        guard sessionState.isRunning,
              activeSessionID == sessionID,
              let parser = liveParser
        else {
            // Stop state or stale session callback: reject without mutating state.
            return []
        }
        if sessionState == .connecting {
            setState(.capturing)
        }
        let emitted = parser.consumeLine(line)
        guard !emitted.isEmpty else { return [] }
        return applyRecord(emitted)
    }

    @discardableResult
    public func ingestLiveChunk(_ chunk: String, sessionID: UUID) async -> [CapturedNotificationSound] {
        guard sessionState.isRunning,
              activeSessionID == sessionID,
              let parser = liveParser
        else {
            return []
        }
        if sessionState == .connecting, !chunk.isEmpty {
            setState(.capturing)
        }
        let emitted = parser.consume(chunk)
        guard !emitted.isEmpty else { return [] }
        return applyRecord(emitted)
    }

    // MARK: - Offline Import & Export

    public func importLogText(_ text: String) async throws -> CaptureImportResult {
        guard text.utf8.count <= limits.maxFileSize * 4 else {
            throw MediaCustomizationError.captureImportInvalid("Log text exceeds size limit.")
        }
        let parser = NotificationSoundLogParser(now: now, options: parserOptions)
        var parsed = parser.consume(text)
        parsed.append(contentsOf: parser.finish())
        let changed = applyRecord(parsed)
        return CaptureImportResult(
            parsedCount: parsed.count,
            changedCount: changed.count,
            changedSounds: changed
        )
    }

    public func importRecordsData(_ data: Data) async throws -> CaptureImportResult {
        guard !data.isEmpty, data.count <= limits.maxFileSize else {
            throw MediaCustomizationError.captureImportInvalid("Import data is empty or exceeds 2 MB limit.")
        }

        let decoded: [CapturedNotificationSound]
        if let envelope = try? PropertyListDecoder().decode(ExportEnvelope.self, from: data),
           envelope.version == Self.schemaVersion {
            decoded = envelope.sounds
        } else if let cache = try? PropertyListDecoder().decode(Cache.self, from: data),
                  cache.version == Self.schemaVersion {
            decoded = cache.sounds
        } else if let list = try? PropertyListDecoder().decode([CapturedNotificationSound].self, from: data) {
            decoded = list
        } else {
            let jsonDecoder = JSONDecoder()
            jsonDecoder.dateDecodingStrategy = .iso8601
            if let envelope = try? jsonDecoder.decode(ExportEnvelope.self, from: data),
               envelope.version == Self.schemaVersion {
                decoded = envelope.sounds
            } else if let list = try? jsonDecoder.decode([CapturedNotificationSound].self, from: data) {
                decoded = list
            } else {
                throw MediaCustomizationError.captureImportInvalid("Unrecognized capture archive format.")
            }
        }

        let changed = applyRecord(decoded)
        return CaptureImportResult(
            parsedCount: decoded.count,
            changedCount: changed.count,
            changedSounds: changed
        )
    }

    public func exportRecordsData() async throws -> Data {
        loadIfNeeded()
        let envelope = ExportEnvelope(
            version: Self.schemaVersion,
            sounds: soundsByID.values.sorted { $0.lastSeen > $1.lastSeen }
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(envelope)
    }

    // MARK: - Store Queries & Mutations

    @discardableResult
    public func record(_ incoming: [CapturedNotificationSound]) async -> [CapturedNotificationSound] {
        applyRecord(incoming)
    }

    public func allSounds() async -> [CapturedNotificationSound] {
        loadIfNeeded()
        return soundsByID.values.sorted { $0.lastSeen > $1.lastSeen }
    }

    public func sounds(for bundleID: String) async -> [CapturedNotificationSound] {
        loadIfNeeded()
        return soundsByID.values
            .filter { $0.bundleID == bundleID }
            .sorted { $0.lastSeen > $1.lastSeen }
    }

    public func observedBundleIDs() async -> Set<String> {
        loadIfNeeded()
        return Set(soundsByID.values.map(\.bundleID))
    }

    public func remove(id: String) async {
        loadIfNeeded()
        guard soundsByID.removeValue(forKey: id) != nil else { return }
        dirty = true
        saveIfDirty()
        emit(.remove(id))
    }

    public func markNeedsReconfirm(bundleIDs: Set<String>) async {
        loadIfNeeded()
        var touched = false
        for (id, var sound) in soundsByID where bundleIDs.contains(sound.bundleID) {
            if sound.needsReconfirm == true { continue }
            sound.needsReconfirm = true
            soundsByID[id] = sound
            touched = true
            emit(.upsert(sound))
        }
        if touched {
            dirty = true
            saveIfDirty()
        }
    }

    public func forget(bundleIDs: Set<String>) async {
        loadIfNeeded()
        var touched = false
        for (id, sound) in soundsByID where bundleIDs.contains(sound.bundleID) {
            soundsByID[id] = nil
            touched = true
            emit(.remove(id))
        }
        if touched {
            dirty = true
            saveIfDirty()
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

    // MARK: - Internals

    private func setState(_ next: CaptureSessionState) {
        guard sessionState != next else { return }
        sessionState = next
        emit(.sessionStateChanged(next))
    }

    @discardableResult
    private func applyRecord(_ incoming: [CapturedNotificationSound]) -> [CapturedNotificationSound] {
        loadIfNeeded()
        var changed: [CapturedNotificationSound] = []

        for raw in incoming {
            var merged = raw
            merged.filename = merged.cleanFilename
            guard isWellFormed(merged) else { continue }
            merged.needsReconfirm = nil
            if let existing = soundsByID[merged.id] {
                merged.lastSeen = max(existing.lastSeen, merged.lastSeen)
                merged.origin = Self.betterOrigin(existing.origin, merged.origin)
                merged.relativeLocation = merged.relativeLocation ?? existing.relativeLocation
                if existing == merged { continue }
            }
            soundsByID[merged.id] = merged
            changed.append(merged)
        }

        guard !changed.isEmpty else { return [] }
        enforceCapacity()
        dirty = true
        saveIfDirty()
        for sound in changed {
            emit(.upsert(sound))
        }
        return changed
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard !deviceID.isEmpty,
              let values = try? indexURL.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey]),
              values.isSymbolicLink != true,
              (values.fileSize ?? Int.max) <= limits.maxFileSize,
              let data = try? Data(contentsOf: indexURL),
              let cache = try? PropertyListDecoder().decode(Cache.self, from: data),
              cache.version == Self.schemaVersion,
              cache.device == deviceID
        else {
            return
        }
        for raw in cache.sounds {
            var sound = raw
            sound.filename = sound.cleanFilename
            guard isWellFormed(sound) else { continue }
            soundsByID[sound.id] = sound
        }
        enforceCapacity()
    }

    private func saveIfDirty() {
        guard dirty, !deviceID.isEmpty else { return }
        let payload = Cache(
            version: Self.schemaVersion,
            device: deviceID,
            sounds: Array(soundsByID.values).sorted { $0.lastSeen > $1.lastSeen }
        )
        do {
            let encoded = try PropertyListEncoder().encode(payload)
            guard encoded.count <= limits.maxFileSize else { return }
            let fm = FileManager()
            try fm.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
            try encoded.write(to: indexURL, options: .atomic)
            let reread = try Data(contentsOf: indexURL, options: .uncached)
            if reread == encoded {
                dirty = false
            }
        } catch {
            // Retain in-memory results if storage is temporarily unavailable.
        }
    }

    private func isWellFormed(_ s: CapturedNotificationSound) -> Bool {
        NotificationSoundLogParser.isValidBundleID(s.bundleID)
            && s.bundleID.utf8.count <= limits.maxBundleLength
            && s.filename.utf8.count <= limits.maxFilenameLength
            && (s.relativeLocation?.utf8.count ?? 0) <= limits.maxLocationLength
            && (s.origin == .system || !s.filename.isEmpty)
    }

    private func subscribe(_ token: UUID, _ continuation: AsyncStream<CapturedSoundEvent>.Continuation) {
        loadIfNeeded()
        subscribers[token] = continuation
        continuation.yield(.snapshot(soundsByID.values.sorted { $0.lastSeen > $1.lastSeen }))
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
        guard soundsByID.count > limits.maxCount else { return }
        let overflow = soundsByID.count - limits.maxCount
        let oldest = soundsByID.values.sorted { $0.lastSeen < $1.lastSeen }.prefix(overflow)
        for sound in oldest {
            soundsByID[sound.id] = nil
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
