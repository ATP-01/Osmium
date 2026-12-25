// SPDX-License-Identifier: GPL-3.0-only
// Derived in part from Facet (PortableSettings.swift, SettingsTransfer.swift).
import Foundation

public enum ConfigMigrationFaultPoint: Sendable, Hashable {
    case failDuringStagingWrite
    case corruptStagedFileBeforeVerify
    case interruptBeforeAtomicCommit
}

public actor ConfigMigrationEngine: ConfigMigrationProtocol {
    public let rootDirectory: URL
    public let storeFileURL: URL
    public let journalFileURL: URL
    private let snapshotsDirectory: URL
    private let stagingDirectory: URL

    private var pendingFault: ConfigMigrationFaultPoint?

    public init(rootDirectory: URL) {
        let standardized = rootDirectory.standardizedFileURL
        self.rootDirectory = standardized
        self.storeFileURL = standardized.appendingPathComponent("config-store.json")
        self.journalFileURL = standardized.appendingPathComponent("migration-journal.json")
        self.snapshotsDirectory = standardized.appendingPathComponent("snapshots", isDirectory: true)
        self.stagingDirectory = standardized.appendingPathComponent("staging", isDirectory: true)
    }

    /// Injects a single-shot fault for failure-safety and interruption-reentry tests.
    public func injectNextFault(_ fault: ConfigMigrationFaultPoint?) {
        self.pendingFault = fault
    }

    public func currentJournal() async throws -> ConfigMigrationJournalEntry? {
        try loadJournal()
    }

    public func inspectStore() async throws -> ConfigStoreInspection {
        let fm = FileManager()
        guard fm.fileExists(atPath: storeFileURL.path) else {
            return ConfigStoreInspection(
                accessMode: .readWrite,
                schemaVersion: OsmiumConfigState.currentSchemaVersion,
                rawSHA256: nil,
                state: OsmiumConfigState(),
                rawDocument: nil
            )
        }

        let rawData: Data
        do {
            rawData = try Data(contentsOf: storeFileURL, options: .uncached)
        } catch {
            throw ConfigMigrationError.ioFailed(error.localizedDescription)
        }

        let rawSHA = ConfigBundleCodec.sha256Hex(rawData)
        let rawJSON: ConfigJSONValue
        do {
            rawJSON = try ConfigBundleCodec.makeDecoder().decode(ConfigJSONValue.self, from: rawData)
        } catch {
            throw ConfigMigrationError.corruptedStore("Invalid JSON in config store: \(error.localizedDescription)")
        }

        guard case .object(let dict) = rawJSON else {
            throw ConfigMigrationError.corruptedStore("Config store root must be a JSON object.")
        }

        guard case .integer(let rawVersion) = dict["schemaVersion"],
              let version = Int(exactly: rawVersion) else {
            throw ConfigMigrationError.corruptedStore("Missing or non-integer schemaVersion.")
        }

        guard version >= 1 else {
            throw ConfigMigrationError.unsupportedVersion(version)
        }

        if version > OsmiumConfigState.currentSchemaVersion {
            return ConfigStoreInspection(
                accessMode: .readOnlyFutureVersion(
                    foundVersion: version,
                    maxSupportedVersion: OsmiumConfigState.currentSchemaVersion
                ),
                schemaVersion: version,
                rawSHA256: rawSHA,
                state: nil,
                rawDocument: rawJSON
            )
        }

        let state: OsmiumConfigState
        do {
            state = try ConfigBundleCodec.makeDecoder().decode(OsmiumConfigState.self, from: rawData)
        } catch {
            throw ConfigMigrationError.corruptedStore("Failed to decode v\(version) store: \(error.localizedDescription)")
        }

        return ConfigStoreInspection(
            accessMode: .readWrite,
            schemaVersion: version,
            rawSHA256: rawSHA,
            state: state,
            rawDocument: rawJSON
        )
    }

    public func currentSnapshot() async throws -> OsmiumConfigState {
        let inspection = try await inspectStore()
        switch inspection.accessMode {
        case .readWrite:
            return inspection.state ?? OsmiumConfigState()
        case .readOnlyFutureVersion(let found, let max):
            throw ConfigMigrationError.futureSchemaReadOnly(
                foundVersion: found,
                maxSupportedVersion: max
            )
        }
    }

    public func previewImport(
        data: Data,
        sourceHint: UpstreamToolSource? = nil,
        options: ConfigImportOptions = ConfigImportOptions()
    ) async throws -> ConfigImportPreview {
        let storeInspection = try await inspectStore()
        let decoded = try ConfigBundleCodec.decode(data, sourceHint: sourceHint, options: options)

        let effectiveAccessMode: ConfigStoreAccessMode
        if case .readOnlyFutureVersion = decoded.accessMode {
            effectiveAccessMode = decoded.accessMode
        } else if case .readOnlyFutureVersion = storeInspection.accessMode {
            effectiveAccessMode = storeInspection.accessMode
        } else {
            effectiveAccessMode = .readWrite
        }

        var missingKnownKeys: Set<String> = []
        var explicitFalseKeys: Set<String> = []
        var conflictingKeys: Set<String> = []
        var combinedUnknowns = decoded.unknownTopLevelFields

        let existingState = storeInspection.state

        for (tool, record) in decoded.toolRecords {
            for missingKey in record.missingKnownKeys {
                missingKnownKeys.insert(missingKey)
            }
            for (key, value) in record.unknownFields {
                combinedUnknowns["\(tool.rawValue).\(key)"] = value
            }
            let existingToolRecord = existingState?.toolConfigs[tool]
            for (key, entry) in record.entries {
                if entry.presence == .present, entry.value == .bool(false) {
                    explicitFalseKeys.insert(key)
                }
                if let existingEntry = existingToolRecord?.entries[key],
                   existingEntry.presence == .present,
                   existingEntry.value != entry.value {
                    conflictingKeys.insert(key)
                }
            }
        }

        return ConfigImportPreview(
            sourceTool: decoded.sourceTool,
            schemaVersion: decoded.schemaVersion,
            accessMode: effectiveAccessMode,
            compatibleKeys: decoded.compatibleKeys,
            ignoredKeys: decoded.ignoredKeys,
            conflictingKeys: Array(conflictingKeys),
            excludedSensitiveKeys: decoded.excludedSensitiveKeys,
            unknownFields: combinedUnknowns,
            missingKnownKeys: Array(missingKnownKeys),
            explicitFalseKeys: Array(explicitFalseKeys),
            presetCount: decoded.statusPresets?.count ?? 0,
            payloadSHA256: decoded.payloadSHA256
        )
    }

    public func migrate(
        data: Data,
        sourceHint: UpstreamToolSource? = nil,
        migrationID: String? = nil,
        options: ConfigImportOptions = ConfigImportOptions()
    ) async throws -> ConfigMigrationReceipt {
        try ensureDirectories()

        // 1. Refuse mutations if existing store is a future schema version
        let inspection = try await inspectStore()
        if case .readOnlyFutureVersion(let found, let max) = inspection.accessMode {
            throw ConfigMigrationError.futureSchemaReadOnly(
                foundVersion: found,
                maxSupportedVersion: max
            )
        }
        let currentState = inspection.state ?? OsmiumConfigState()

        // 2. Decode & validate incoming payload BEFORE writing anything to disk
        let decoded = try ConfigBundleCodec.decode(data, sourceHint: sourceHint, options: options)
        if case .readOnlyFutureVersion(let found, let max) = decoded.accessMode {
            throw ConfigMigrationError.futureSchemaReadOnly(
                foundVersion: found,
                maxSupportedVersion: max
            )
        }

        let resolvedMigrationID = migrationID
            ?? "mig-\(decoded.sourceTool.rawValue)-v\(decoded.schemaVersion)-\(decoded.payloadSHA256.prefix(16))"

        let unknownCount = decoded.unknownTopLevelFields.count
            + decoded.toolRecords.values.reduce(0) { $0 + $1.unknownFields.count }

        // 3. Idempotent reentry: if already applied, return without mutating store
        if currentState.appliedMigrationIDs.contains(resolvedMigrationID) {
            let currentSHA = try inspection.rawSHA256
                ?? ConfigBundleCodec.sha256Hex(ConfigBundleCodec.makeEncoder().encode(currentState))
            if var journal = try loadJournal(),
               journal.migrationID == resolvedMigrationID,
               journal.state == .inProgress {
                journal.state = .completed
                journal.updatedAt = Date()
                try saveJournal(journal)
            }
            return ConfigMigrationReceipt(
                migrationID: resolvedMigrationID,
                status: .alreadyApplied,
                sourceTool: decoded.sourceTool,
                sourceSchemaVersion: decoded.schemaVersion,
                resultingStoreSHA256: currentSHA,
                snapshotSHA256: nil,
                excludedSensitiveKeys: decoded.excludedSensitiveKeys,
                preservedUnknownFieldCount: unknownCount
            )
        }

        // 4. Resume interrupted migration if journal holds an in-progress record for the same ID
        if let existingJournal = try loadJournal(), existingJournal.state == .inProgress {
            if existingJournal.migrationID == resolvedMigrationID {
                return try commitFromJournal(existingJournal)
            } else {
                try rollbackInterruptedJournal(existingJournal)
            }
        }

        // 5. Capture consistent pre-migration snapshot of existing on-disk config store
        let safeID = ConfigBundleCodec.sha256Hex(Data(resolvedMigrationID.utf8))
        let snapshotRelPath = "snapshots/\(safeID).json"
        let snapshotURL = rootDirectory.appendingPathComponent(snapshotRelPath)
        let fm = FileManager()
        var snapshotSHA256: String?
        if fm.fileExists(atPath: storeFileURL.path) {
            let existingBytes = try Data(contentsOf: storeFileURL, options: .uncached)
            let expectedSnapshotSHA = ConfigBundleCodec.sha256Hex(existingBytes)
            try AtomicFileIO.writeAtomically(existingBytes, to: snapshotURL)
            let rereadSnapshot = try Data(contentsOf: snapshotURL, options: .uncached)
            let actualSnapshotSHA = ConfigBundleCodec.sha256Hex(rereadSnapshot)
            guard actualSnapshotSHA == expectedSnapshotSHA else {
                throw ConfigMigrationError.verificationFailed(
                    expectedDigest: expectedSnapshotSHA,
                    actualDigest: actualSnapshotSHA
                )
            }
            snapshotSHA256 = expectedSnapshotSHA
        }

        // 6. Build merged candidate state in memory
        let candidate = merge(
            base: currentState,
            decoded: decoded,
            migrationID: resolvedMigrationID,
            options: options
        )

        let candidateData = try ConfigBundleCodec.makeEncoder().encode(candidate)
        // Self-verify round-trip decode before staging
        _ = try ConfigBundleCodec.makeDecoder().decode(OsmiumConfigState.self, from: candidateData)
        let stagedSHA256 = ConfigBundleCodec.sha256Hex(candidateData)

        let stagedRelPath = "staging/\(safeID).json"
        let stagedURL = rootDirectory.appendingPathComponent(stagedRelPath)

        // 7. Stage candidate bytes & verify readback (failure here leaves original config untouched)
        if consumeFault(.failDuringStagingWrite) {
            let failedJournal = ConfigMigrationJournalEntry(
                migrationID: resolvedMigrationID,
                sourceTool: decoded.sourceTool,
                sourceSchemaVersion: decoded.schemaVersion,
                state: .failed,
                snapshotRelativePath: snapshotSHA256 != nil ? snapshotRelPath : nil,
                snapshotSHA256: snapshotSHA256,
                stagedRelativePath: nil,
                stagedSHA256: nil,
                excludedSensitiveKeys: decoded.excludedSensitiveKeys,
                preservedUnknownFieldCount: unknownCount,
                failureReason: "Simulated failure during staging write."
            )
            try saveJournal(failedJournal)
            throw ConfigMigrationError.migrationFailed(
                migrationID: resolvedMigrationID,
                reason: "Simulated failure during staging write."
            )
        }

        try AtomicFileIO.writeAtomically(candidateData, to: stagedURL)

        if consumeFault(.corruptStagedFileBeforeVerify) {
            try AtomicFileIO.writeAtomically(Data("CORRUPTED_STAGED_DATA".utf8), to: stagedURL)
        }

        let stagedReread = try Data(contentsOf: stagedURL, options: .uncached)
        let stagedActualSHA = ConfigBundleCodec.sha256Hex(stagedReread)
        guard stagedActualSHA == stagedSHA256 else {
            try? fm.removeItem(at: stagedURL)
            let failedJournal = ConfigMigrationJournalEntry(
                migrationID: resolvedMigrationID,
                sourceTool: decoded.sourceTool,
                sourceSchemaVersion: decoded.schemaVersion,
                state: .failed,
                snapshotRelativePath: snapshotSHA256 != nil ? snapshotRelPath : nil,
                snapshotSHA256: snapshotSHA256,
                stagedRelativePath: nil,
                stagedSHA256: nil,
                excludedSensitiveKeys: decoded.excludedSensitiveKeys,
                preservedUnknownFieldCount: unknownCount,
                failureReason: "Staged file digest mismatch."
            )
            try saveJournal(failedJournal)
            throw ConfigMigrationError.verificationFailed(
                expectedDigest: stagedSHA256,
                actualDigest: stagedActualSHA
            )
        }

        // 8. Record in-progress journal before atomic swap so crashes can resume cleanly
        var journal = ConfigMigrationJournalEntry(
            migrationID: resolvedMigrationID,
            sourceTool: decoded.sourceTool,
            sourceSchemaVersion: decoded.schemaVersion,
            state: .inProgress,
            snapshotRelativePath: snapshotSHA256 != nil ? snapshotRelPath : nil,
            snapshotSHA256: snapshotSHA256,
            stagedRelativePath: stagedRelPath,
            stagedSHA256: stagedSHA256,
            excludedSensitiveKeys: decoded.excludedSensitiveKeys,
            preservedUnknownFieldCount: unknownCount
        )
        try saveJournal(journal)

        if consumeFault(.interruptBeforeAtomicCommit) {
            throw ConfigMigrationError.migrationFailed(
                migrationID: resolvedMigrationID,
                reason: "Simulated interruption before atomic commit."
            )
        }

        // 9. Atomic commit + post-write readback verification
        return try finalizeCommit(
            journal: &journal,
            stagedData: stagedReread,
            stagedURL: stagedURL,
            expectedSHA256: stagedSHA256,
            status: .applied
        )
    }

    public func resumeInterruptedMigrationIfNeeded() async throws -> ConfigMigrationReceipt? {
        try ensureDirectories()
        guard let journal = try loadJournal(), journal.state == .inProgress else {
            return nil
        }

        let inspection = try await inspectStore()
        if case .readOnlyFutureVersion(let found, let max) = inspection.accessMode {
            throw ConfigMigrationError.futureSchemaReadOnly(
                foundVersion: found,
                maxSupportedVersion: max
            )
        }

        if let currentState = inspection.state,
           currentState.appliedMigrationIDs.contains(journal.migrationID) {
            var completed = journal
            completed.state = .completed
            completed.updatedAt = Date()
            try saveJournal(completed)
            if let stagedRel = journal.stagedRelativePath {
                try? FileManager().removeItem(at: rootDirectory.appendingPathComponent(stagedRel))
            }
            let currentSHA = try inspection.rawSHA256
                ?? ConfigBundleCodec.sha256Hex(ConfigBundleCodec.makeEncoder().encode(currentState))
            return ConfigMigrationReceipt(
                migrationID: journal.migrationID,
                status: .alreadyApplied,
                sourceTool: journal.sourceTool,
                sourceSchemaVersion: journal.sourceSchemaVersion,
                resultingStoreSHA256: currentSHA,
                snapshotSHA256: journal.snapshotSHA256,
                excludedSensitiveKeys: journal.excludedSensitiveKeys,
                preservedUnknownFieldCount: journal.preservedUnknownFieldCount
            )
        }

        return try commitFromJournal(journal)
    }

    public func exportConfig(
        format: ConfigExportFormat,
        options: ConfigExportOptions = ConfigExportOptions()
    ) async throws -> ConfigExportPackage {
        let state = try await currentSnapshot()
        return try ConfigBundleCodec.export(state: state, format: format, options: options)
    }

    // MARK: - Merge & Commit Internals

    private func merge(
        base: OsmiumConfigState,
        decoded: DecodedConfigDocument,
        migrationID: String,
        options: ConfigImportOptions
    ) -> OsmiumConfigState {
        var next = base

        if let incomingStatus = decoded.statusBar {
            next.statusBar = incomingStatus
        }
        if !decoded.statusBarPresence.isEmpty {
            for (key, presence) in decoded.statusBarPresence {
                if presence == .present || next.statusBarPresence[key] == nil {
                    next.statusBarPresence[key] = presence
                }
            }
        }

        if let incomingPresets = decoded.statusPresets {
            if options.replaceStatusPresets {
                next.statusPresets = incomingPresets
            } else {
                var byID: [String: PortableStatusPreset] = [:]
                for preset in next.statusPresets {
                    byID[preset.id] = preset
                }
                for preset in incomingPresets {
                    byID[preset.id] = preset
                }
                next.statusPresets = byID.values.sorted {
                    $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
            }
        }

        for (tool, incomingRecord) in decoded.toolRecords {
            if var existing = next.toolConfigs[tool] {
                for (key, entry) in incomingRecord.entries {
                    existing.entries[key] = entry
                }
                for (key, value) in incomingRecord.unknownFields {
                    existing.unknownFields[key] = value
                }
                let knownKeys = UpstreamToolSchemaCatalog.knownKeys(for: tool)
                let presentOriginalKeys = Set(
                    existing.entries.values
                        .filter { $0.presence == .present }
                        .map(\.originalKey)
                )
                existing.missingKnownKeys = knownKeys.filter { !presentOriginalKeys.contains($0) }.sorted()
                existing.lastMigratedAt = Date()
                next.toolConfigs[tool] = existing
            } else {
                next.toolConfigs[tool] = incomingRecord
            }
        }

        for (key, value) in decoded.unknownTopLevelFields {
            next.unknownTopLevelFields[key] = value
        }

        if !next.appliedMigrationIDs.contains(migrationID) {
            next.appliedMigrationIDs.append(migrationID)
        }
        next.updatedAt = Date()
        return next
    }

    private func commitFromJournal(_ journal: ConfigMigrationJournalEntry) throws -> ConfigMigrationReceipt {
        guard let stagedRel = journal.stagedRelativePath,
              let expectedSHA = journal.stagedSHA256 else {
            try rollbackInterruptedJournal(journal)
            throw ConfigMigrationError.migrationFailed(
                migrationID: journal.migrationID,
                reason: "Interrupted migration has no staged payload; rolled back to previous snapshot."
            )
        }

        let stagedURL = rootDirectory.appendingPathComponent(stagedRel)
        let fm = FileManager()
        guard fm.fileExists(atPath: stagedURL.path) else {
            try rollbackInterruptedJournal(journal)
            throw ConfigMigrationError.migrationFailed(
                migrationID: journal.migrationID,
                reason: "Staged file missing for interrupted migration; rolled back."
            )
        }

        let stagedData = try Data(contentsOf: stagedURL, options: .uncached)
        let actualSHA = ConfigBundleCodec.sha256Hex(stagedData)
        guard actualSHA == expectedSHA else {
            try rollbackInterruptedJournal(journal)
            throw ConfigMigrationError.verificationFailed(
                expectedDigest: expectedSHA,
                actualDigest: actualSHA
            )
        }

        // Validate staged JSON decodes cleanly before committing
        _ = try ConfigBundleCodec.makeDecoder().decode(OsmiumConfigState.self, from: stagedData)

        var mutableJournal = journal
        return try finalizeCommit(
            journal: &mutableJournal,
            stagedData: stagedData,
            stagedURL: stagedURL,
            expectedSHA256: expectedSHA,
            status: .resumedAndApplied
        )
    }

    private func finalizeCommit(
        journal: inout ConfigMigrationJournalEntry,
        stagedData: Data,
        stagedURL: URL,
        expectedSHA256: String,
        status: ConfigMigrationStatus
    ) throws -> ConfigMigrationReceipt {
        let fm = FileManager()
        do {
            try AtomicFileIO.writeAtomically(stagedData, to: storeFileURL)
            let committedData = try Data(contentsOf: storeFileURL, options: .uncached)
            let committedSHA = ConfigBundleCodec.sha256Hex(committedData)
            guard committedSHA == expectedSHA256 else {
                try restoreSnapshotIfPresent(journal: journal)
                journal.state = .rolledBack
                journal.failureReason = "Post-commit verification mismatch."
                journal.updatedAt = Date()
                try saveJournal(journal)
                throw ConfigMigrationError.verificationFailed(
                    expectedDigest: expectedSHA256,
                    actualDigest: committedSHA
                )
            }

            journal.state = .completed
            journal.updatedAt = Date()
            try saveJournal(journal)
            try? fm.removeItem(at: stagedURL)

            return ConfigMigrationReceipt(
                migrationID: journal.migrationID,
                status: status,
                sourceTool: journal.sourceTool,
                sourceSchemaVersion: journal.sourceSchemaVersion,
                resultingStoreSHA256: committedSHA,
                snapshotSHA256: journal.snapshotSHA256,
                excludedSensitiveKeys: journal.excludedSensitiveKeys,
                preservedUnknownFieldCount: journal.preservedUnknownFieldCount
            )
        } catch let error as ConfigMigrationError {
            throw error
        } catch {
            try? restoreSnapshotIfPresent(journal: journal)
            journal.state = .rolledBack
            journal.failureReason = error.localizedDescription
            journal.updatedAt = Date()
            try? saveJournal(journal)
            throw ConfigMigrationError.ioFailed(error.localizedDescription)
        }
    }

    private func rollbackInterruptedJournal(_ journal: ConfigMigrationJournalEntry) throws {
        try restoreSnapshotIfPresent(journal: journal)
        var rolledBack = journal
        rolledBack.state = .rolledBack
        rolledBack.failureReason = "Rolled back interrupted migration."
        rolledBack.updatedAt = Date()
        try saveJournal(rolledBack)
        if let stagedRel = journal.stagedRelativePath {
            try? FileManager().removeItem(at: rootDirectory.appendingPathComponent(stagedRel))
        }
    }

    private func restoreSnapshotIfPresent(journal: ConfigMigrationJournalEntry) throws {
        guard let snapRel = journal.snapshotRelativePath,
              let expectedSnapSHA = journal.snapshotSHA256 else {
            return
        }
        let snapURL = rootDirectory.appendingPathComponent(snapRel)
        let fm = FileManager()
        guard fm.fileExists(atPath: snapURL.path) else {
            throw ConfigMigrationError.ioFailed("Missing pre-migration snapshot at \(snapRel).")
        }
        let snapData = try Data(contentsOf: snapURL, options: .uncached)
        let actualSnapSHA = ConfigBundleCodec.sha256Hex(snapData)
        guard actualSnapSHA == expectedSnapSHA else {
            throw ConfigMigrationError.verificationFailed(
                expectedDigest: expectedSnapSHA,
                actualDigest: actualSnapSHA
            )
        }
        try AtomicFileIO.writeAtomically(snapData, to: storeFileURL)
    }

    private func ensureDirectories() throws {
        let fm = FileManager()
        for dir in [rootDirectory, snapshotsDirectory, stagingDirectory] {
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                throw ConfigMigrationError.ioFailed(error.localizedDescription)
            }
        }
    }

    private func loadJournal() throws -> ConfigMigrationJournalEntry? {
        let fm = FileManager()
        guard fm.fileExists(atPath: journalFileURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: journalFileURL, options: .uncached)
            return try ConfigBundleCodec.makeDecoder().decode(ConfigMigrationJournalEntry.self, from: data)
        } catch {
            throw ConfigMigrationError.corruptedStore("Invalid migration journal: \(error.localizedDescription)")
        }
    }

    private func saveJournal(_ journal: ConfigMigrationJournalEntry) throws {
        do {
            let data = try ConfigBundleCodec.makeEncoder().encode(journal)
            try AtomicFileIO.writeAtomically(data, to: journalFileURL)
        } catch {
            throw ConfigMigrationError.ioFailed("Failed to save migration journal: \(error.localizedDescription)")
        }
    }

    private func consumeFault(_ expected: ConfigMigrationFaultPoint) -> Bool {
        if pendingFault == expected {
            pendingFault = nil
            return true
        }
        return false
    }
}
