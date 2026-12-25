// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX (GestaltDocument.swift: GestaltFileStore.commit, OriginalValues)
// — Copyright (C) 2026 huamidev (GPL-3.0-only).
import CryptoKit
import Foundation

public actor GestaltRepository: GestaltRepositoryProtocol {
    private let deviceURL: URL
    private let storageDirectory: URL
    private let deviceID: String
    private let executor: AuthorizedFileTransactionExecutor
    private let writeStrategy: AuthorizedWriteStrategy
    private let additionalLayouts: [MobileGestaltCacheLayout]

    public init(
        deviceURL: URL = URL(fileURLWithPath: GestaltKeys.defaultDevicePath),
        storageDirectory: URL,
        deviceID: String,
        executor: AuthorizedFileTransactionExecutor,
        writeStrategy: AuthorizedWriteStrategy = .inPlace,
        additionalLayouts: [MobileGestaltCacheLayout] = []
    ) {
        self.deviceURL = deviceURL.standardizedFileURL
        self.storageDirectory = storageDirectory.standardizedFileURL
        self.deviceID = deviceID
        self.executor = executor
        self.writeStrategy = writeStrategy
        self.additionalLayouts = additionalLayouts
    }

    private var asset: Asset {
        Asset(
            id: "mobilegestalt:\(deviceID):\(deviceURL.lastPathComponent)",
            deviceID: deviceID,
            kind: .mobileGestalt,
            logicalKey: deviceURL.path
        )
    }

    private var originalsURL: URL {
        storageDirectory.appendingPathComponent("OriginalValues.plist", isDirectory: false)
    }

    public func loadDevice() async throws -> GestaltDocumentSnapshot {
        try readDevice(persistHistory: true)
    }

    /// Inspect without creating a baseline backup or migrating the ledger.
    public func inspectDevice() throws -> GestaltDocumentSnapshot {
        try readDevice(persistHistory: false)
    }

    private func readDevice(persistHistory: Bool) throws -> GestaltDocumentSnapshot {
        let state = try executor.readSnapshot(at: deviceURL)
        guard let data = state.data else {
            throw SystemTweaksError.ioFailed("MobileGestalt plist not found at \(deviceURL.path).")
        }
        let document = try GestaltDocument(data: data)
        let originals = try loadOriginals(for: document, persistHistory: persistHistory)

        let existingBackups = try listBackups()
        if persistHistory && !existingBackups.contains(where: { $0.source == .device && $0.deviceID == deviceID }) {
            var baseline = document
            for (key, entry) in originals.fields {
                try baseline.setTyped(entry.typedValue, for: key)
            }
            if let audio = originals.cachedOptions,
               let resolved = try? MobileGestaltLayoutResolver.resolve(in: baseline, additionalProfiles: additionalLayouts),
               let flags = try? DeviceCacheOptions.resolveOriginalFlags(audio, in: baseline, using: resolved) {
                try baseline.setCacheOptions(flags, using: resolved)
            }
            if let wapi = originals.wapi,
               let resolved = try? MobileGestaltLayoutResolver.resolve(in: baseline, additionalProfiles: additionalLayouts),
               let value = try? DeviceCacheOptions.resolveOriginalWAPI(wapi, in: baseline, using: resolved) {
                try baseline.setWAPI(value, using: resolved)
            }
            let hasOriginals = !originals.fields.isEmpty || originals.cachedOptions != nil || originals.wapi != nil
            let initialData = hasOriginals ? try baseline.encoded() : data
            try saveBackup(
                initialData,
                source: .device,
                reason: hasOriginals ? "Original values snapshot" : "Initial backup"
            )
        }

        return GestaltDocumentSnapshot(
            data: data,
            source: .device,
            name: "MobileGestalt",
            generation: document.generation,
            originals: originals.fields,
            cachedOptionsOriginal: originals.cachedOptions,
            wapiOriginal: originals.wapi
        )
    }

    public func loadLocal(data: Data, name: String) async throws -> GestaltDocumentSnapshot {
        let document = try GestaltDocument(data: data)
        return GestaltDocumentSnapshot(
            data: data,
            source: .local,
            name: name,
            generation: document.generation
        )
    }

    public func backups() async throws -> [GestaltBackupRecord] {
        try listBackups()
    }

    public func saveManualBackup(from snapshot: GestaltDocumentSnapshot) async throws -> GestaltBackupRecord {
        if snapshot.source == .device {
            let state = try executor.readSnapshot(at: deviceURL)
            guard let data = state.data else {
                throw SystemTweaksError.ioFailed("MobileGestalt plist not found.")
            }
            return try saveBackup(data, source: .device, reason: "Manual backup")
        } else {
            return try saveBackup(snapshot.data, source: .local, reason: "Manual backup")
        }
    }

    public func backupData(for record: GestaltBackupRecord) throws -> Data {
        let fileURL = storageDirectory.appendingPathComponent(record.filename, isDirectory: false)
        let data = try Data(contentsOf: fileURL)
        guard data.count == record.byteCount,
              record.sha256.map({ $0 == digestHex(data) }) ?? true else {
            throw SystemTweaksError.backupVerificationFailed("Backup payload size or SHA-256 verification failed.")
        }
        _ = try GestaltDocument(data: data)
        return data
    }

    public func applyPatch(
        _ patch: CapabilityPatch,
        expected: GestaltDocumentSnapshot
    ) async throws -> GestaltDocumentSnapshot {
        let baseDoc = try GestaltDocument(data: expected.data)
        let layout = try? MobileGestaltLayoutResolver.resolve(in: baseDoc, additionalProfiles: additionalLayouts)
        let edited = try baseDoc.applying(patch: patch, snapshot: expected, layout: layout)
        return try await commit(
            edited,
            expected: expected,
            restoring: nil,
            originallyAbsentKeys: patch.originallyAbsentRemovalKeys,
            recordingRestoredHardware: false
        )
    }

    public func restoreBackup(
        _ record: GestaltBackupRecord,
        expected: GestaltDocumentSnapshot
    ) async throws -> GestaltDocumentSnapshot {
        let restoredData = try backupData(for: record)
        let restoredDoc = try GestaltDocument(data: restoredData)
        return try await commit(
            restoredDoc,
            expected: expected,
            restoring: record,
            originallyAbsentKeys: [],
            recordingRestoredHardware: false
        )
    }

    public func restoreOriginalKeys(
        _ keys: Set<String>,
        expected: GestaltDocumentSnapshot
    ) async throws -> GestaltDocumentSnapshot {
        guard !keys.isEmpty else { return expected }
        let baseDoc = try GestaltDocument(data: expected.data)
        var edited = baseDoc
        let saved: GestaltOriginalValues
        if expected.source == .device {
            saved = try loadOriginals(for: baseDoc)
        } else {
            saved = GestaltOriginalValues(
                fields: expected.originals,
                cachedOptions: expected.cachedOptionsOriginal,
                wapi: expected.wapiOriginal
            )
        }

        for key in keys {
            if let recorded = saved.fields[key] ?? expected.originals[key] {
                try edited.setTyped(recorded.typedValue, for: key)
            }
        }

        if edited.matches(baseDoc) {
            return expected
        }
        return try await commit(
            edited,
            expected: expected,
            restoring: nil,
            originallyAbsentKeys: [],
            recordingRestoredHardware: false
        )
    }

    public func restoreHardwareIdentity(
        from record: GestaltBackupRecord,
        expected: GestaltDocumentSnapshot,
        physicalProduct: String,
        physicalBoard: String
    ) async throws -> GestaltDocumentSnapshot {
        guard record.source == .device, record.deviceID == deviceID, record.sha256 != nil else {
            throw SystemTweaksError.deviceIdentityMismatch("A verified original hardware backup matching this device and cache is required.")
        }
        let original = try GestaltDocument(data: backupData(for: record))
        return try await restoreHardwareIdentity(
            from: original,
            expected: expected,
            physicalProduct: physicalProduct,
            physicalBoard: physicalBoard
        )
    }

    public func restoreHardwareIdentity(
        from imported: GestaltDocumentSnapshot,
        expected: GestaltDocumentSnapshot,
        physicalProduct: String,
        physicalBoard: String
    ) async throws -> GestaltDocumentSnapshot {
        guard imported.source == .local, imported.ownershipVerified else {
            throw SystemTweaksError.deviceIdentityMismatch("Imported plist ownership could not be verified on this device.")
        }
        let original = try GestaltDocument(data: imported.data)
        return try await restoreHardwareIdentity(
            from: original,
            expected: expected,
            physicalProduct: physicalProduct,
            physicalBoard: physicalBoard
        )
    }

    private func restoreHardwareIdentity(
        from original: GestaltDocument,
        expected: GestaltDocumentSnapshot,
        physicalProduct: String,
        physicalBoard: String
    ) async throws -> GestaltDocumentSnapshot {
        let currentDoc = try GestaltDocument(data: expected.data)
        guard expected.source == .device,
              !physicalProduct.isEmpty,
              !physicalBoard.isEmpty,
              original.extra[GestaltKeys.productType] as? String == physicalProduct,
              (original.extra[GestaltKeys.hardwareModel] as? String)?.lowercased() == physicalBoard.lowercased(),
              let cpu = Self.olderDeviceCPU(for: physicalProduct),
              original.extra[GestaltKeys.cpu] as? String == cpu,
              GestaltKeys.hardwareIdentity.allSatisfy({ (original.extra[$0] as? String)?.isEmpty == false }),
              original.preservesDeviceIdentity(of: currentDoc),
              let originalCache = original.cacheData,
              originalCache == currentDoc.cacheData else {
            throw SystemTweaksError.deviceIdentityMismatch("Backup does not match this device's verified physical hardware identity.")
        }
        try original.validateGenerationMatch(against: currentDoc)

        var edited = currentDoc
        for key in GestaltKeys.hardwareIdentity {
            edited.set(original.extra[key], for: key)
        }
        if edited.matches(currentDoc) {
            let liveState = try executor.readSnapshot(at: deviceURL)
            guard liveState.data == expected.data else {
                throw SystemTweaksError.baselineChanged("MobileGestalt changed since it was loaded.")
            }
            return expected
        }

        return try await commit(
            edited,
            expected: expected,
            restoring: nil,
            originallyAbsentKeys: [],
            recordingRestoredHardware: true
        )
    }

    public func commit(
        _ edited: GestaltDocument,
        expected: GestaltDocumentSnapshot,
        restoring record: GestaltBackupRecord? = nil,
        originallyAbsentKeys: Set<String> = [],
        recordingRestoredHardware: Bool = false
    ) async throws -> GestaltDocumentSnapshot {
        let expectedDoc = try GestaltDocument(data: expected.data)

        guard expected.source != .device || edited.preservesDeviceIdentity(of: expectedDoc) else {
            throw SystemTweaksError.deviceIdentityMutationForbidden
        }

        if record == nil {
            let layout = try? MobileGestaltLayoutResolver.resolve(in: expectedDoc, additionalProfiles: additionalLayouts)
            try DeviceCacheOptions.validateEdit(from: expectedDoc, to: edited, using: layout)
        }

        guard originallyAbsentKeys.allSatisfy({ edited.extra[$0] == nil }) else {
            throw SystemTweaksError.validationFailed("The selected added fields must be removed before applying.")
        }

        let output = try edited.encoded()

        if expected.source == .local {
            _ = try saveBackup(expected.data, source: .local, reason: "Before editing")
            var originals = try recordOriginals(from: expected, baseDoc: expectedDoc, to: edited)
            for key in originallyAbsentKeys {
                originals.fields[key] = .absent
            }
            let ownershipVerified = record == nil && expected.ownershipVerified
            return GestaltDocumentSnapshot(
                data: output,
                source: .local,
                name: expected.name,
                generation: edited.generation,
                originals: originals.fields,
                cachedOptionsOriginal: originals.cachedOptions,
                wapiOriginal: originals.wapi,
                ownershipVerified: ownershipVerified
            )
        }

        // Cross-generation MobileGestalt restoration or commit is strictly rejected.
        try edited.validateGenerationMatch(against: expectedDoc)

        if let record {
            guard record.source == .device,
                  record.deviceID == deviceID,
                  edited.matchesIdentity(expectedDoc) else {
                throw SystemTweaksError.deviceIdentityMismatch("This backup does not belong to this device.")
            }
        }

        // One authorization handle wraps the whole device commit
        // (baseline read, executor precheck/write/reread, final
        // readback): upstream GestaltX races once per commit, while
        // re-acquiring per step exhausted the race on device (-44).
        let handle = try executor.lease.acquireHandle(to: deviceURL)
        let heldLease = executor.lease
        defer { heldLease.releaseHandle(handle) }
        let executor = executor.withDirectLease()
        let liveState: (snapshot: FileSnapshot, data: Data?, permissions: Int?)
        do {
            liveState = try executor.readSnapshot(at: deviceURL)
        } catch {
            heldLease.invalidateIfAccessDenied(error, handle: handle)
            throw error
        }
        guard let currentData = liveState.data, currentData == expected.data else {
            throw SystemTweaksError.baselineChanged("MobileGestalt changed since it was loaded. Refresh before applying edits.")
        }

        if record != nil, originallyAbsentKeys.isEmpty, edited.matches(expectedDoc) {
            return expected
        }

        // Resolve existing history BEFORE creating the pre-write backup so today's
        // modified file cannot be mistaken for an untouched baseline.
        let saved = try loadOriginals(for: expectedDoc)
        _ = try saveBackup(
            currentData,
            source: .device,
            reason: record == nil ? "Before applying" : "Before restoring"
        )

        var mergedOriginals = expected.originals
        mergedOriginals.merge(saved.fields) { _, persisted in persisted }
        let mergedSnapshot = GestaltDocumentSnapshot(
            data: expected.data,
            source: expected.source,
            name: expected.name,
            generation: expected.generation,
            originals: mergedOriginals,
            cachedOptionsOriginal: saved.cachedOptions ?? expected.cachedOptionsOriginal,
            wapiOriginal: saved.wapi ?? expected.wapiOriginal,
            ownershipVerified: expected.ownershipVerified
        )

        var nextOriginals = try recordOriginals(from: mergedSnapshot, baseDoc: expectedDoc, to: edited)
        if recordingRestoredHardware {
            for key in GestaltKeys.hardwareIdentity {
                nextOriginals.fields[key] = try OriginalPlistEntry(rawValue: edited.extra[key])
            }
        }
        nextOriginals.unavailableCacheOriginals = saved.unavailableCacheOriginals
        for key in originallyAbsentKeys {
            nextOriginals.fields[key] = .absent
        }

        // Persist OriginalValues ledger before touching the system plist.
        try saveOriginals(nextOriginals, for: expectedDoc)

        let expectedBase = FileSnapshot(
            existed: true,
            sha256: TextDiffEngine.sha256Hex(currentData),
            bytes: Int64(currentData.count)
        )
        let writeRequest = AuthorizedWriteRequest(
            asset: asset,
            targetURL: deviceURL,
            targetData: output,
            expectedBaseSnapshot: expectedBase,
            strategy: writeStrategy,
            note: record == nil ? "MobileGestalt patch" : "MobileGestalt restore \(record!.id.uuidString.prefix(8))",
            postWriteValidator: { rereadData in
                guard let rereadData else {
                    throw SystemTweaksError.writeVerificationFailed("MobileGestalt file disappeared after write.")
                }
                let readbackDoc = try GestaltDocument(data: rereadData)
                guard edited.matches(readbackDoc) else {
                    throw SystemTweaksError.writeVerificationFailed("MobileGestalt readback did not match edited plist and value types.")
                }
            }
        )

        let receipt: WriteReceipt
        let rereadState: (snapshot: FileSnapshot, data: Data?, permissions: Int?)
        do {
            receipt = try await executor.commit(writeRequest)
            rereadState = try executor.readSnapshot(at: deviceURL)
        } catch {
            heldLease.invalidateIfAccessDenied(error, handle: handle)
            throw error
        }
        guard let finalData = rereadState.data else {
            throw SystemTweaksError.writeVerificationFailed("MobileGestalt file disappeared after write.")
        }
        let finalDoc = try GestaltDocument(data: finalData)
        guard edited.matches(finalDoc) else {
            throw SystemTweaksError.writeVerificationFailed(
                "MobileGestalt committed but final readback did not match edited values.")
        }

        return GestaltDocumentSnapshot(
            data: finalData,
            source: .device,
            name: expected.name,
            generation: edited.generation,
            originals: nextOriginals.fields,
            cachedOptionsOriginal: nextOriginals.cachedOptions,
            wapiOriginal: nextOriginals.wapi,
            commitReceipt: receipt
        )
    }

    // MARK: - OriginalValues Ledger & Cross-Generation Migration

    private func recordOriginals(
        from baseline: GestaltDocumentSnapshot,
        baseDoc: GestaltDocument,
        to edited: GestaltDocument
    ) throws -> GestaltOriginalValues {
        var recorded = baseline.originals
        let beforeExtra = baseDoc.extra
        let afterExtra = edited.extra

        for key in Set(beforeExtra.keys).union(afterExtra.keys) where recorded[key] == nil {
            switch (beforeExtra[key], afterExtra[key]) {
            case (nil, nil):
                continue
            case (let a?, let b?) where PlistValueKind.valuesEqual(a, b):
                continue
            default:
                recorded[key] = try OriginalPlistEntry(rawValue: beforeExtra[key])
            }
        }

        let layout = try? MobileGestaltLayoutResolver.resolve(in: baseDoc, additionalProfiles: additionalLayouts)
        var audio = baseline.cachedOptionsOriginal
        if audio == nil,
           let before = try? DeviceCacheOptions.makeCachedOptionsOriginal(from: baseDoc, using: layout),
           let after = try? DeviceCacheOptions.flags(in: edited, using: layout),
           before.flags != after {
            audio = before
        }

        var wapi = baseline.wapiOriginal
        if wapi == nil,
           let before = try? DeviceCacheOptions.makeWAPIOriginal(from: baseDoc, using: layout),
           let after = try? DeviceCacheOptions.wapi(in: edited, using: layout),
           before.enabled != after {
            wapi = before
        }

        return GestaltOriginalValues(fields: recorded, cachedOptions: audio, wapi: wapi)
    }

    private func identity(of document: GestaltDocument) -> [String: String] {
        var result: [String: String] = [:]
        for key in [GestaltKeys.uniqueDeviceIDHash, GestaltKeys.serialNumberHash] {
            if let value = document.extra[key] as? String {
                result[key] = value
            }
        }
        return result
    }

    public func loadOriginals(for document: GestaltDocument, persistHistory: Bool = true) throws -> GestaltOriginalValues {
        let fm = FileManager()
        guard fm.fileExists(atPath: originalsURL.path) else {
            let recovered = try recoverOriginals(from: document)
            if persistHistory && (!recovered.fields.isEmpty || recovered.cachedOptions != nil || recovered.wapi != nil) {
                try saveOriginals(recovered, for: document)
            }
            return recovered
        }

        guard let data = try? Data(contentsOf: originalsURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              plist["version"] as? Int == 1,
              let savedID = plist["deviceID"] as? String,
              let savedIdentity = plist["identity"] as? [String: String],
              let values = plist["values"] as? [String: [String: Any]] else {
            throw SystemTweaksError.missingOriginalBaseline("OriginalValues.plist could not be decoded.")
        }

        guard savedID == deviceID,
              savedIdentity.allSatisfy({ document.extra[$0.key] as? String == $0.value }) else {
            throw SystemTweaksError.deviceIdentityMismatch("OriginalValues.plist belongs to a different device.")
        }

        var originals: [String: OriginalPlistEntry] = [:]
        for (key, entry) in values {
            guard let exists = entry["exists"] as? Bool, exists == (entry["value"] != nil) else {
                throw SystemTweaksError.missingOriginalBaseline("Corrupt OriginalValues entry for key '\(key)'.")
            }
            originals[key] = try OriginalPlistEntry(rawValue: entry["value"])
        }

        var audio: CachedOptionsOriginal?
        if let entry = plist["faceTimeAudio"] {
            guard let bytes = entry as? Data,
                  let decoded = try? PropertyListDecoder().decode(CachedOptionsOriginal.self, from: bytes) else {
                throw SystemTweaksError.missingOriginalBaseline("Corrupt faceTimeAudio entry in OriginalValues.plist.")
            }
            audio = decoded
        }

        var wapi: WAPIOriginal?
        if let entry = plist["wapi"] {
            guard let bytes = entry as? Data,
                  let decoded = try? PropertyListDecoder().decode(WAPIOriginal.self, from: bytes) else {
                throw SystemTweaksError.missingOriginalBaseline("Corrupt wapi entry in OriginalValues.plist.")
            }
            wapi = decoded
        }

        let needsMigration = plist["cacheHistoryRecovered"] as? Bool != true
        if needsMigration && (audio == nil || wapi == nil) {
            let recovered = try recoverOriginals(from: document)
            audio = audio ?? recovered.cachedOptions
            wapi = wapi ?? recovered.wapi
        }

        var unavailable: [String: Set<String>] = [:]
        if let stored = plist["unavailableCacheOriginals"] as? [String: Any] {
            for (key, value) in stored {
                if let uuid = value as? String {
                    unavailable[key] = [uuid]
                } else if let uuids = value as? [String] {
                    unavailable[key] = Set(uuids)
                } else {
                    throw SystemTweaksError.missingOriginalBaseline("Corrupt unavailableCacheOriginals metadata.")
                }
            }
        }

        let currentUUID = document.cacheUUID ?? ""
        let migrateAudio = audio.map { $0.layoutUUID.caseInsensitiveCompare(currentUUID) != .orderedSame } == true
            && !(unavailable["faceTimeAudio"]?.contains { $0.caseInsensitiveCompare(currentUUID) == .orderedSame } ?? false)
        let migrateWAPI = wapi.map { $0.layoutUUID.caseInsensitiveCompare(currentUUID) != .orderedSame } == true
            && !(unavailable["wapi"]?.contains { $0.caseInsensitiveCompare(currentUUID) == .orderedSame } ?? false)

        if migrateAudio || migrateWAPI {
            let baseline = try recoverCacheBaseline(from: document)
            if migrateAudio {
                if let recovered = baseline.cachedOptions {
                    audio = recovered
                } else {
                    unavailable["faceTimeAudio", default: []].insert(currentUUID)
                }
            }
            if migrateWAPI {
                if let recovered = baseline.wapi {
                    wapi = recovered
                } else {
                    unavailable["wapi", default: []].insert(currentUUID)
                }
            }
            if persistHistory { try archiveOriginals(data) }
        }

        let state = GestaltOriginalValues(
            fields: originals,
            cachedOptions: audio,
            wapi: wapi,
            unavailableCacheOriginals: unavailable
        )
        if persistHistory && (needsMigration || migrateAudio || migrateWAPI) {
            try saveOriginals(state, for: document)
        }
        return state
    }

    private func recoverCacheBaseline(from current: GestaltDocument) throws -> GestaltOriginalValues {
        let records = try listBackups()
            .filter { $0.source == .device && $0.deviceID == deviceID && ["Before applying", "Before restoring"].contains($0.reason) }
            .sorted { $0.date < $1.date }
        let layout = try? MobileGestaltLayoutResolver.resolve(in: current, additionalProfiles: additionalLayouts)
        for record in records {
            guard let data = try? backupData(for: record),
                  let document = try? GestaltDocument(data: data) else {
                return GestaltOriginalValues()
            }
            guard document.matchesIdentity(current),
                  document.generation.matches(current.generation) else {
                continue
            }
            return GestaltOriginalValues(
                cachedOptions: try? DeviceCacheOptions.makeCachedOptionsOriginal(from: document, using: layout),
                wapi: try? DeviceCacheOptions.makeWAPIOriginal(from: document, using: layout)
            )
        }
        return GestaltOriginalValues()
    }

    private func recoverOriginals(from current: GestaltDocument) throws -> GestaltOriginalValues {
        let fm = FileManager()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: storageDirectory.path, isDirectory: &isDir), isDir.boolValue else {
            return GestaltOriginalValues()
        }
        let records = try listBackups()
            .filter { $0.source == .device && $0.deviceID == deviceID && ["Before applying", "Before restoring"].contains($0.reason) }
            .sorted { $0.date < $1.date }
        var previous: GestaltDocument?
        var originals = GestaltOriginalValues()
        for record in records {
            let document = try GestaltDocument(data: backupData(for: record))
            guard document.matchesIdentity(current),
                  document.generation.matches(current.generation) else {
                continue
            }
            if let prev = previous {
                let snap = GestaltDocumentSnapshot(
                    data: Data(),
                    source: .device,
                    name: "",
                    generation: prev.generation,
                    originals: originals.fields,
                    cachedOptionsOriginal: originals.cachedOptions,
                    wapiOriginal: originals.wapi
                )
                originals = try recordOriginals(from: snap, baseDoc: prev, to: document)
            }
            previous = document
        }
        if let prev = previous {
            let snap = GestaltDocumentSnapshot(
                data: Data(),
                source: .device,
                name: "",
                generation: prev.generation,
                originals: originals.fields,
                cachedOptionsOriginal: originals.cachedOptions,
                wapiOriginal: originals.wapi
            )
            originals = try recordOriginals(from: snap, baseDoc: prev, to: current)
        }
        return originals
    }

    private func archiveOriginals(_ data: Data) throws {
        try FileManager().createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let url = storageDirectory.appendingPathComponent("OriginalValues-\(digestHex(data)).plist", isDirectory: false)
        if !FileManager().fileExists(atPath: url.path) {
            try AtomicFileIO.writeAtomically(data, to: url)
        }
        guard (try? Data(contentsOf: url)) == data else {
            throw SystemTweaksError.backupVerificationFailed("Archived OriginalValues could not be verified.")
        }
    }

    private func saveOriginals(_ originals: GestaltOriginalValues, for document: GestaltDocument) throws {
        try FileManager().createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        var serializedFields: [String: [String: Any]] = [:]
        for (key, entry) in originals.fields {
            switch entry {
            case .absent:
                serializedFields[key] = ["exists": false]
            case .present(let typed):
                serializedFields[key] = ["exists": true, "value": try typed.decodeRaw()]
            }
        }
        var plist: [String: Any] = [
            "version": 1,
            "cacheHistoryRecovered": true,
            "deviceID": deviceID,
            "identity": identity(of: document),
            "values": serializedFields
        ]
        if !originals.unavailableCacheOriginals.isEmpty {
            plist["unavailableCacheOriginals"] = originals.unavailableCacheOriginals.mapValues { $0.sorted() }
        }
        if let audio = originals.cachedOptions {
            plist["faceTimeAudio"] = try PropertyListEncoder().encode(audio)
        }
        if let wapi = originals.wapi {
            plist["wapi"] = try PropertyListEncoder().encode(wapi)
        }
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        try AtomicFileIO.writeAtomically(data, to: originalsURL)
        guard (try? Data(contentsOf: originalsURL)) == data else {
            throw SystemTweaksError.backupVerificationFailed("OriginalValues.plist could not be saved and verified.")
        }
    }

    private func listBackups() throws -> [GestaltBackupRecord] {
        let fm = FileManager()
        guard fm.fileExists(atPath: storageDirectory.path) else { return [] }
        let urls = try fm.contentsOfDirectory(at: storageDirectory, includingPropertiesForKeys: nil)
        let decoder = AtomicFileIO.makeDecoder()
        return urls
            .filter { $0.pathExtension == "json" }
            .compactMap { url -> GestaltBackupRecord? in
                guard let data = try? Data(contentsOf: url),
                      let record = try? decoder.decode(GestaltBackupRecord.self, from: data),
                      UUID(uuidString: url.deletingPathExtension().lastPathComponent) == record.id,
                      fm.fileExists(atPath: storageDirectory.appendingPathComponent(record.filename).path) else {
                    return nil
                }
                return record
            }
            .sorted { $0.date > $1.date }
    }

    @discardableResult
    private func saveBackup(
        _ data: Data,
        source: GestaltDocumentSource,
        reason: String
    ) throws -> GestaltBackupRecord {
        _ = try GestaltDocument(data: data)
        try FileManager().createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let record = GestaltBackupRecord(
            id: UUID(),
            date: Date(),
            reason: reason,
            source: source,
            deviceID: deviceID,
            byteCount: data.count,
            sha256: digestHex(data)
        )
        let payloadURL = storageDirectory.appendingPathComponent(record.filename, isDirectory: false)
        try AtomicFileIO.writeAtomically(data, to: payloadURL)
        guard (try? Data(contentsOf: payloadURL)) == data else {
            throw SystemTweaksError.backupVerificationFailed("MobileGestalt backup verification failed.")
        }
        let metaURL = storageDirectory.appendingPathComponent(record.id.uuidString + ".json", isDirectory: false)
        let metaBytes = try AtomicFileIO.makeEncoder().encode(record)
        try AtomicFileIO.writeAtomically(metaBytes, to: metaURL)
        return record
    }

    private func digestHex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func olderDeviceCPU(for product: String) -> String? {
        switch product {
        case "iPhone12,1", "iPhone12,3", "iPhone12,5", "iPhone12,8": return "t8030"
        case "iPhone13,1", "iPhone13,2", "iPhone13,3", "iPhone13,4": return "t8101"
        case "iPhone14,2", "iPhone14,3", "iPhone14,4", "iPhone14,5",
             "iPhone14,6", "iPhone14,7", "iPhone14,8": return "t8110"
        case "iPhone15,2", "iPhone15,3", "iPhone15,4", "iPhone15,5": return "t8120"
        default: return nil
        }
    }
}
