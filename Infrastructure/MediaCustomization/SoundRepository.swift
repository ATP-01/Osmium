// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX AppSoundStore.swift (GPL-3.0-only),
// Facet ToneStore.swift (GPL-3.0-only), and Regitela CallTone.swift (GPL-3.0-only).
import Darwin
import Foundation

public actor SoundRepository: SoundRepositoryProtocol {
    public typealias ContainerResolver = @Sendable (MediaTargetApp) throws -> MediaAuthorizedRoot
    public typealias GroupResolver = @Sendable (MediaTargetApp, String) throws -> MediaAuthorizedRoot
    public typealias GroupInventory = @Sendable (MediaTargetApp) -> [String]
    public typealias ToneWriteHook = @Sendable (String, Int) throws -> Void

    private let storageDirectory: URL
    private let callToneBackupDirectory: URL
    private let deviceID: String
    private let codec: any SoundCodecProtocol
    private let journalRecorder: MediaJournalRecorder
    private let containerResolver: ContainerResolver?
    private let groupResolver: GroupResolver?
    private let groupInventory: GroupInventory?
    private let callToneSpecs: [CallToneSpec]
    private let beforeCallToneWrite: ToneWriteHook?

    public init(
        storageDirectory: URL,
        deviceID: String,
        journalStore: any JournalStoreProtocol,
        blobStore: (any BlobStoreProtocol)? = nil,
        codec: any SoundCodecProtocol = SoundCodec(),
        containerResolver: ContainerResolver? = nil,
        groupResolver: GroupResolver? = nil,
        groupInventory: GroupInventory? = nil,
        callToneSpecs: [CallToneSpec] = CallToneSpec.defaultSpecs,
        beforeCallToneWrite: ToneWriteHook? = nil
    ) {
        self.storageDirectory = storageDirectory.standardizedFileURL
        self.callToneBackupDirectory = self.storageDirectory.appendingPathComponent("CallToneBackups", isDirectory: true)
        self.deviceID = deviceID
        self.codec = codec
        self.journalRecorder = MediaJournalRecorder(journalStore: journalStore, blobStore: blobStore)
        self.containerResolver = containerResolver
        self.groupResolver = groupResolver
        self.groupInventory = groupInventory
        self.callToneSpecs = callToneSpecs
        self.beforeCallToneWrite = beforeCallToneWrite
    }

    public static func validNewName(_ name: String) -> Bool {
        !name.hasPrefix(".") && name.utf8.count <= 200 && AppSoundDirectory.validPath("Library/Sounds/" + name)
    }

    public static func validIdentifier(_ identifier: String) -> Bool {
        identifier.contains(".")
            && identifier.utf8.count <= 255
            && identifier != "."
            && identifier != ".."
            && identifier.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46
            }
    }

    // MARK: - App Sounds

    public func scan(app: MediaTargetApp) async throws -> AppSoundScanResult {
        var files: [AppSoundEntry] = []
        var partial = false

        do {
            let scan = try withAppDirectory(app: app, group: nil) { _, directory in
                try directory.scan()
            }
            files = scan.files
            partial = scan.partial
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            partial = true
        }

        let groups = groupInventory?(app) ?? []
        for group in groups.sorted() {
            try Task.checkCancellation()
            do {
                let scan = try withAppDirectory(app: app, group: group) { _, directory in
                    try directory.scan()
                }
                files.append(contentsOf: scan.files.map { entry in
                    var copy = entry
                    copy.group = group
                    return copy
                })
                partial = partial || scan.partial
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                partial = true
            }
        }

        return AppSoundScanResult(files: files, partial: partial)
    }

    public func select(entry: AppSoundEntry, app: MediaTargetApp) async throws -> AppSoundSelection {
        try withAppDirectory(app: app, group: entry.group) { _, directory in
            let current = try directory.read(entry.path)
            guard current.device == entry.device, current.inode == entry.inode else {
                throw MediaCustomizationError.fileChanged(entry.path)
            }
            let suffix = (entry.path as NSString).pathExtension
            let info = try codec.inspect(current.data, fileExtension: suffix, maxDuration: SoundCodec.maximumDuration)
            let saved = try? directory.original(entry.path, app: app.id)
            let inLedger = entry.group == nil && namedOverrideLedger(appID: app.id).contains(entry.path)
            let isAdded = (saved?.originallyAbsent == true) || (saved == nil && inLedger)
            return AppSoundSelection(
                entry: entry,
                current: current,
                streamInfo: info,
                canRestore: saved != nil || inLedger,
                isAddedOverride: isAdded
            )
        }
    }

    public func prepareReplacement(
        importedData: Data,
        sourceExtension: String,
        selection: AppSoundSelection
    ) throws -> Data {
        try codec.transcodeReplacement(
            importedData,
            sourceExtension: sourceExtension,
            matching: selection.current.data,
            targetExtension: (selection.entry.path as NSString).pathExtension
        )
    }

    public func prepareNamedReplacement(
        importedData: Data,
        sourceExtension: String,
        targetName: String
    ) throws -> Data {
        guard Self.validNewName(targetName) else {
            throw MediaCustomizationError.invalidFileName(targetName)
        }
        return try codec.transcodeNamedReplacement(
            importedData,
            sourceExtension: sourceExtension,
            targetExtension: (targetName as NSString).pathExtension
        )
    }

    public func createNamedSound(
        name: String,
        importedData: Data,
        sourceExtension: String,
        app: MediaTargetApp
    ) async throws -> MediaTransactionReceipt {
        let prepared = try prepareNamedReplacement(
            importedData: importedData,
            sourceExtension: sourceExtension,
            targetName: name
        )
        return try await createPreparedNamedSound(name: name, data: prepared, app: app)
    }

    public func createPreparedNamedSound(
        name: String,
        data: Data,
        app: MediaTargetApp
    ) async throws -> MediaTransactionReceipt {
        guard Self.validNewName(name) else {
            throw MediaCustomizationError.invalidFileName(name)
        }
        let targetSuffix = (name as NSString).pathExtension
        _ = try codec.inspect(data, fileExtension: targetSuffix, maxDuration: SoundCodec.maximumDuration)

        let relativePath = "Library/Sounds/" + name
        let assetID = soundAssetID(appID: app.id, group: nil, path: relativePath)
        let taskID = UUID()

        var journals = try await journalRecorder.prepareBatch(
            taskID: taskID,
            items: [
                MediaJournalItemSpec(
                    assetID: assetID,
                    relativePath: relativePath,
                    beforeExisted: false,
                    beforeData: nil,
                    afterExisted: true,
                    afterData: data
                )
            ]
        )

        var enteredWrite = false
        do {
            try await journalRecorder.transition(&journals[0], to: .writing)
            enteredWrite = true
            try withAppDirectory(app: app, group: nil) { _, directory in
                try directory.createNamedSound(name, app: app.id, data: data)
            }

            try await journalRecorder.transition(&journals[0], to: .verifying)
            let verifiedData = try withAppDirectory(app: app, group: nil) { _, directory in
                try directory.read(relativePath).data
            }
            guard MediaDigest.sha256Hex(verifiedData) == MediaDigest.sha256Hex(data) else {
                throw MediaCustomizationError.verificationFailed(
                    path: relativePath,
                    detail: "SHA-256 mismatch after creating named sound."
                )
            }

            markNamedOverrideLedger(appID: app.id, path: relativePath, present: true)
            try await journalRecorder.transition(&journals[0], to: .completed)

            return MediaTransactionReceipt(
                taskID: taskID,
                transactionIDs: [journals[0].id],
                affectedPaths: [relativePath],
                verified: true
            )
        } catch {
            if enteredWrite {
                await journalRecorder.markRollingBackBestEffort(
                    &journals,
                    indices: [0],
                    errorMessage: error.localizedDescription
                )
                let rollbackOutcome = rollbackCreatedNamedSound(relativePath: relativePath, expectedData: data, app: app)
                await journalRecorder.markFailedBestEffort(
                    &journals,
                    indices: [0],
                    errorMessage: error.localizedDescription,
                    needsManualResolution: !rollbackOutcome
                )
            } else {
                await journalRecorder.markFailedBestEffort(
                    &journals,
                    indices: [0],
                    errorMessage: error.localizedDescription
                )
            }
            throw error
        }
    }

    public func replaceSound(
        selection: AppSoundSelection,
        importedData: Data,
        sourceExtension: String,
        app: MediaTargetApp
    ) async throws -> MediaTransactionReceipt {
        let prepared = try prepareReplacement(
            importedData: importedData,
            sourceExtension: sourceExtension,
            selection: selection
        )
        return try await applyPreparedReplacement(prepared, selection: selection, app: app)
    }

    public func applyPreparedReplacement(
        _ data: Data,
        selection: AppSoundSelection,
        app: MediaTargetApp
    ) async throws -> MediaTransactionReceipt {
        let suffix = (selection.entry.path as NSString).pathExtension
        let outputInfo = try codec.inspect(data, fileExtension: suffix, maxDuration: SoundCodec.maximumDuration)
        let targetInfo = try codec.inspect(
            selection.current.data,
            fileExtension: suffix,
            maxDuration: SoundCodec.maximumDuration
        )
        guard outputInfo.formatID == targetInfo.formatID,
              outputInfo.sampleRate == targetInfo.sampleRate,
              outputInfo.channels == targetInfo.channels
        else {
            throw MediaCustomizationError.unsupportedAudioFormat(suffix)
        }

        let path = selection.entry.path
        let assetID = soundAssetID(appID: app.id, group: selection.entry.group, path: path)
        let taskID = UUID()

        var journals = try await journalRecorder.prepareBatch(
            taskID: taskID,
            items: [
                MediaJournalItemSpec(
                    assetID: assetID,
                    relativePath: path,
                    beforeExisted: true,
                    beforeData: selection.current.data,
                    afterExisted: true,
                    afterData: data
                )
            ]
        )

        var enteredWrite = false
        do {
            try withAppDirectory(app: app, group: selection.entry.group) { _, directory in
                let current = try directory.read(path)
                guard current.device == selection.current.device,
                      current.inode == selection.current.inode,
                      current.data == selection.current.data
                else {
                    throw MediaCustomizationError.fileChanged(path)
                }
                try directory.backup(path, app: app.id, file: current, replacement: data)
            }

            try await journalRecorder.transition(&journals[0], to: .writing)
            enteredWrite = true
            try withAppDirectory(app: app, group: selection.entry.group) { _, directory in
                try directory.replace(path, expected: selection.current, data: data)
            }

            try await journalRecorder.transition(&journals[0], to: .verifying)
            let reread = try withAppDirectory(app: app, group: selection.entry.group) { _, directory in
                try directory.read(path).data
            }
            guard MediaDigest.sha256Hex(reread) == MediaDigest.sha256Hex(data) else {
                throw MediaCustomizationError.verificationFailed(
                    path: path,
                    detail: "SHA-256 mismatch after replacing sound."
                )
            }

            try await journalRecorder.transition(&journals[0], to: .completed)
            return MediaTransactionReceipt(
                taskID: taskID,
                transactionIDs: [journals[0].id],
                affectedPaths: [path],
                verified: true
            )
        } catch {
            if enteredWrite {
                await journalRecorder.markRollingBackBestEffort(
                    &journals,
                    indices: [0],
                    errorMessage: error.localizedDescription
                )
                let rolledBack = rollbackReplacedSound(
                    path: path,
                    group: selection.entry.group,
                    original: selection.current,
                    app: app
                )
                await journalRecorder.markFailedBestEffort(
                    &journals,
                    indices: [0],
                    errorMessage: error.localizedDescription,
                    needsManualResolution: !rolledBack
                )
            } else {
                await journalRecorder.markFailedBestEffort(
                    &journals,
                    indices: [0],
                    errorMessage: error.localizedDescription
                )
            }
            throw error
        }
    }

    public func removeAddedSound(
        selection: AppSoundSelection,
        app: MediaTargetApp
    ) async throws -> MediaTransactionReceipt {
        let path = selection.entry.path
        let canRemoveAsAdded: Bool = try withAppDirectory(app: app, group: selection.entry.group) { _, directory in
            let saved = try? directory.original(path, app: app.id)
            if let saved {
                return saved.originallyAbsent
            }
            return selection.entry.group == nil && namedOverrideLedger(appID: app.id).contains(path)
        }
        guard canRemoveAsAdded else {
            throw MediaCustomizationError.notAnAddedSound(path)
        }
        return try await restoreSound(selection: selection, app: app)
    }

    public func restoreSound(
        selection: AppSoundSelection,
        app: MediaTargetApp
    ) async throws -> MediaTransactionReceipt {
        let path = selection.entry.path
        let group = selection.entry.group
        let assetID = soundAssetID(appID: app.id, group: group, path: path)
        let taskID = UUID()

        enum RestoreAction {
            case removeAdded(current: AppSoundFileSnapshot)
            case replaceOriginal(current: AppSoundFileSnapshot, backup: ContainerBackupOriginals.Backup)
        }

        let action: RestoreAction = try withAppDirectory(app: app, group: group) { _, directory in
            let current = try directory.read(path)
            let saved = try? directory.original(path, app: app.id)
            if saved == nil, group == nil, namedOverrideLedger(appID: app.id).contains(path) {
                return .removeAdded(current: current)
            }
            guard let saved else {
                throw MediaCustomizationError.noOriginalBackup(path)
            }
            if saved.originallyAbsent {
                return .removeAdded(current: current)
            }
            return .replaceOriginal(current: current, backup: saved)
        }

        let spec: MediaJournalItemSpec
        switch action {
        case .removeAdded(let current):
            spec = MediaJournalItemSpec(
                assetID: assetID,
                relativePath: path,
                beforeExisted: true,
                beforeData: current.data,
                afterExisted: false,
                afterData: nil
            )
        case .replaceOriginal(let current, let backup):
            spec = MediaJournalItemSpec(
                assetID: assetID,
                relativePath: path,
                beforeExisted: true,
                beforeData: current.data,
                afterExisted: true,
                afterData: backup.data
            )
        }

        var journals = try await journalRecorder.prepareBatch(taskID: taskID, items: [spec])
        var enteredWrite = false

        do {
            try await journalRecorder.transition(&journals[0], to: .writing)
            enteredWrite = true

            switch action {
            case .removeAdded(let current):
                try withAppDirectory(app: app, group: group) { _, directory in
                    try directory.removeAddedSound(path, expected: current, app: app.id)
                }
                try await journalRecorder.transition(&journals[0], to: .verifying)
                let stillExists = try withAppDirectory(app: app, group: group) { _, directory in
                    try directory.exists(path)
                }
                guard !stillExists else {
                    throw MediaCustomizationError.verificationFailed(
                        path: path,
                        detail: "Added sound still exists after removal."
                    )
                }
                if group == nil {
                    markNamedOverrideLedger(appID: app.id, path: path, present: false)
                }

            case .replaceOriginal(let current, let backup):
                if current.data != backup.data {
                    try withAppDirectory(app: app, group: group) { _, directory in
                        try directory.replace(
                            path,
                            expected: current,
                            data: backup.data,
                            mode: backup.mode,
                            protection: backup.protection
                        )
                    }
                }
                try await journalRecorder.transition(&journals[0], to: .verifying)
                let reread = try withAppDirectory(app: app, group: group) { _, directory in
                    try directory.read(path).data
                }
                guard MediaDigest.sha256Hex(reread) == MediaDigest.sha256Hex(backup.data) else {
                    throw MediaCustomizationError.verificationFailed(
                        path: path,
                        detail: "Restored original sound bytes did not match backup."
                    )
                }
                if group == nil {
                    markNamedOverrideLedger(appID: app.id, path: path, present: false)
                }
            }

            try await journalRecorder.transition(&journals[0], to: .completed)
            return MediaTransactionReceipt(
                taskID: taskID,
                transactionIDs: [journals[0].id],
                affectedPaths: [path],
                verified: true
            )
        } catch {
            if enteredWrite {
                await journalRecorder.markRollingBackBestEffort(
                    &journals,
                    indices: [0],
                    errorMessage: error.localizedDescription
                )
                let rolledBack: Bool
                switch action {
                case .removeAdded(let current):
                    rolledBack = rollbackRemovedAddedSound(path: path, previousData: current.data, app: app)
                case .replaceOriginal(let current, _):
                    rolledBack = rollbackReplacedSound(path: path, group: group, original: current, app: app)
                }
                await journalRecorder.markFailedBestEffort(
                    &journals,
                    indices: [0],
                    errorMessage: error.localizedDescription,
                    needsManualResolution: !rolledBack
                )
            } else {
                await journalRecorder.markFailedBestEffort(
                    &journals,
                    indices: [0],
                    errorMessage: error.localizedDescription
                )
            }
            throw error
        }
    }

    // MARK: - Call Recording Disclosure Tones

    public func inspectCallTones(in authorizedRoot: MediaAuthorizedRoot) async throws -> CallToneInspection {
        let hashes = loadCallToneSilencedHashes()
        var statuses: [CallToneFileStatus] = []
        var silentCount = 0
        var presentCount = 0
        var anyLocked = false
        var anyRequiredBackup = false

        for spec in callToneSpecs {
            let fileURL = try validatedToneURL(spec: spec, in: authorizedRoot)
            let data = try readOptionalToneFile(fileURL)
            let backupURL = callToneBackupURL(for: spec)
            let fm = FileManager()
            let hasBackup = fm.fileExists(atPath: backupURL.path)
            if !spec.optional && hasBackup {
                anyRequiredBackup = true
            }

            guard let data else {
                statuses.append(
                    CallToneFileStatus(
                        name: spec.name,
                        present: false,
                        silent: false,
                        locked: false,
                        hasBackup: hasBackup,
                        byteCount: 0,
                        peakAmplitude: nil,
                        sha256: nil
                    )
                )
                continue
            }

            presentCount += 1
            let digest = MediaDigest.sha256Hex(data)
            let peak = try codec.peakAmplitude(of: data, fileExtension: spec.fileExtension)
            let isSilent = (hashes[spec.name] == digest && peak <= SoundCodec.silencePeakThreshold)
                || peak <= SoundCodec.silencePeakThreshold
            if isSilent { silentCount += 1 }
            let locked = Self.isImmutableLocked(fileURL)
            if locked { anyLocked = true }

            statuses.append(
                CallToneFileStatus(
                    name: spec.name,
                    present: true,
                    silent: isSilent,
                    locked: locked,
                    hasBackup: hasBackup,
                    byteCount: data.count,
                    peakAmplitude: peak,
                    sha256: digest
                )
            )
        }

        let state: CallToneState
        if presentCount == 0 || silentCount == 0 {
            state = .original
        } else if silentCount == presentCount {
            state = .silenced
        } else {
            state = .partial
        }

        let fm = FileManager()
        let backupDates: [Date] = callToneSpecs.compactMap { spec in
            let url = callToneBackupURL(for: spec)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return nil }
            return attrs[.modificationDate] as? Date
        }

        let hasAnyBackup = anyRequiredBackup || statuses.contains { $0.hasBackup }
        return CallToneInspection(
            state: state,
            isLocked: anyLocked,
            hasBackup: hasAnyBackup,
            backupDate: backupDates.max(),
            files: statuses
        )
    }

    public func silenceCallTones(
        in authorizedRoot: MediaAuthorizedRoot,
        lockAfterSilence: Bool = false
    ) async throws -> MediaTransactionReceipt {
        let inspection = try await inspectCallTones(in: authorizedRoot)
        if inspection.isLocked {
            throw MediaCustomizationError.toneFilesLocked
        }

        var currentFiles: [(spec: CallToneSpec, url: URL, data: Data)] = []
        for spec in callToneSpecs {
            let url = try validatedToneURL(spec: spec, in: authorizedRoot)
            if let data = try readOptionalToneFile(url) {
                currentFiles.append((spec, url, data))
            } else if !spec.optional {
                throw MediaCustomizationError.fileNotFound(spec.name)
            }
        }
        guard !currentFiles.isEmpty else {
            throw MediaCustomizationError.noModifiableTones
        }

        // Back up non-silent originals first; never save silence as an original.
        try saveCallToneBackups(currentFiles)

        // Generate all silence payloads before touching any target file.
        var planned: [(spec: CallToneSpec, url: URL, before: Data, after: Data)] = []
        for item in currentFiles {
            let alreadySilent = try codec.isSilent(
                item.data,
                fileExtension: item.spec.fileExtension,
                threshold: SoundCodec.silencePeakThreshold
            )
            if alreadySilent { continue }
            let silent = try codec.generateSilence(like: item.data, fileExtension: item.spec.fileExtension)
            planned.append((item.spec, item.url, item.data, silent))
        }

        let taskID = UUID()
        if planned.isEmpty {
            if lockAfterSilence {
                try await setCallTonesLocked(true, in: authorizedRoot)
            }
            return MediaTransactionReceipt(
                taskID: taskID,
                transactionIDs: [],
                affectedPaths: [],
                verified: true
            )
        }

        let journalSpecs = planned.map { item in
            MediaJournalItemSpec(
                assetID: callToneAssetID(scope: authorizedRoot.scopeIdentifier, name: item.spec.name),
                relativePath: item.spec.name,
                beforeExisted: true,
                beforeData: item.before,
                afterExisted: true,
                afterData: item.after
            )
        }
        var journals = try await journalRecorder.prepareBatch(taskID: taskID, items: journalSpecs)

        var touchedIndices: [Int] = []
        do {
            for (index, item) in planned.enumerated() {
                try await journalRecorder.transition(&journals[index], to: .writing)
                touchedIndices.append(index)
                try beforeCallToneWrite?(item.spec.name, index)
                try Self.writeToneFile(item.after, to: item.url)

                try await journalRecorder.transition(&journals[index], to: .verifying)
                let reread = try Data(contentsOf: item.url, options: .uncached)
                guard reread == item.after else {
                    throw MediaCustomizationError.verificationFailed(
                        path: item.spec.name,
                        detail: "Written tone bytes did not match silence payload."
                    )
                }
                let peak = try codec.peakAmplitude(of: reread, fileExtension: item.spec.fileExtension)
                guard peak <= SoundCodec.silencePeakThreshold else {
                    throw MediaCustomizationError.verificationFailed(
                        path: item.spec.name,
                        detail: "Written tone peak exceeded silence threshold."
                    )
                }
                try await journalRecorder.transition(&journals[index], to: .completed)
            }
        } catch {
            await journalRecorder.markRollingBackBestEffort(
                &journals,
                indices: touchedIndices,
                errorMessage: error.localizedDescription
            )
            var failedRollbackIndices: [Int] = []
            for index in touchedIndices.reversed() {
                let item = planned[index]
                do {
                    try? Self.setImmutableLock(false, on: item.url)
                    try Self.writeToneFile(item.before, to: item.url)
                    let verify = try Data(contentsOf: item.url, options: .uncached)
                    guard verify == item.before else {
                        failedRollbackIndices.append(index)
                        continue
                    }
                } catch {
                    failedRollbackIndices.append(index)
                }
            }
            let cleanIndices = Array(journals.indices).filter { !failedRollbackIndices.contains($0) }
            await journalRecorder.markFailedBestEffort(
                &journals,
                indices: cleanIndices,
                errorMessage: error.localizedDescription,
                needsManualResolution: false
            )
            await journalRecorder.markFailedBestEffort(
                &journals,
                indices: failedRollbackIndices,
                errorMessage: "Rollback failed after: \(error.localizedDescription)",
                needsManualResolution: true
            )
            if !failedRollbackIndices.isEmpty {
                let names = failedRollbackIndices.map { planned[$0].spec.name }.joined(separator: ", ")
                throw MediaCustomizationError.rollbackFailed(
                    path: names,
                    cause: error.localizedDescription,
                    rollbackError: "Could not verify original bytes after rollback."
                )
            }
            throw error
        }

        var hashes = loadCallToneSilencedHashes()
        for item in planned {
            hashes[item.spec.name] = MediaDigest.sha256Hex(item.after)
        }
        saveCallToneSilencedHashes(hashes)

        if lockAfterSilence {
            // Silence is already applied+verified; a lock failure
            // must disclose that and roll back partial locks, or
            // the user is stuck locked behind a bare failure.
            var locked: [(name: String, url: URL)] = []
            do {
                for item in currentFiles {
                    try Self.setImmutableLock(true, on: item.url)
                    locked.append((item.spec.name, item.url))
                }
            } catch {
                var stuck: [String] = []
                for entry in locked {
                    do { try Self.setImmutableLock(false, on: entry.url) }
                    catch { stuck.append(entry.name) }
                }
                throw MediaCustomizationError.rollbackFailed(
                    path: stuck.isEmpty ? locked.map(\.name).joined(separator: ", ") : stuck.joined(separator: ", "),
                    cause: "Silence was applied, but locking failed: \(error.localizedDescription)",
                    rollbackError: stuck.isEmpty
                        ? "Partial locks were rolled back."
                        : "These tones remain locked; unlock before restore.")
            }
        }

        return MediaTransactionReceipt(
            taskID: taskID,
            transactionIDs: journals.map(\.id),
            affectedPaths: planned.map { $0.spec.name },
            verified: true
        )
    }

    public func restoreCallTones(in authorizedRoot: MediaAuthorizedRoot) async throws -> MediaTransactionReceipt {
        let inspection = try await inspectCallTones(in: authorizedRoot)
        if inspection.isLocked {
            throw MediaCustomizationError.toneFilesLocked
        }

        var planned: [(spec: CallToneSpec, url: URL, before: Data, after: Data)] = []
        for spec in callToneSpecs {
            let url = try validatedToneURL(spec: spec, in: authorizedRoot)
            guard let current = try readOptionalToneFile(url) else {
                if !spec.optional {
                    throw MediaCustomizationError.fileNotFound(spec.name)
                }
                continue
            }
            let backupURL = callToneBackupURL(for: spec)
            let fm = FileManager()
            guard fm.fileExists(atPath: backupURL.path),
                  let backupData = try? Data(contentsOf: backupURL, options: .uncached),
                  !backupData.isEmpty
            else {
                let isCurrentlySilent = (try? codec.isSilent(
                    current,
                    fileExtension: spec.fileExtension,
                    threshold: SoundCodec.silencePeakThreshold
                )) ?? false
                if isCurrentlySilent {
                    throw MediaCustomizationError.noOriginalBackup(spec.name)
                }
                continue
            }
            if current != backupData {
                planned.append((spec, url, current, backupData))
            }
        }

        let taskID = UUID()
        guard !planned.isEmpty else {
            return MediaTransactionReceipt(
                taskID: taskID,
                transactionIDs: [],
                affectedPaths: [],
                verified: true
            )
        }

        let journalSpecs = planned.map { item in
            MediaJournalItemSpec(
                assetID: callToneAssetID(scope: authorizedRoot.scopeIdentifier, name: item.spec.name),
                relativePath: item.spec.name,
                beforeExisted: true,
                beforeData: item.before,
                afterExisted: true,
                afterData: item.after
            )
        }
        var journals = try await journalRecorder.prepareBatch(taskID: taskID, items: journalSpecs)
        var touchedIndices: [Int] = []

        do {
            for (index, item) in planned.enumerated() {
                try await journalRecorder.transition(&journals[index], to: .writing)
                touchedIndices.append(index)
                try beforeCallToneWrite?(item.spec.name, index)
                try Self.writeToneFile(item.after, to: item.url)

                try await journalRecorder.transition(&journals[index], to: .verifying)
                let reread = try Data(contentsOf: item.url, options: .uncached)
                guard reread == item.after else {
                    throw MediaCustomizationError.verificationFailed(
                        path: item.spec.name,
                        detail: "Restored tone bytes did not match backup."
                    )
                }
                try await journalRecorder.transition(&journals[index], to: .completed)
            }
        } catch {
            await journalRecorder.markRollingBackBestEffort(
                &journals,
                indices: touchedIndices,
                errorMessage: error.localizedDescription
            )
            var failedRollbackIndices: [Int] = []
            for index in touchedIndices.reversed() {
                let item = planned[index]
                do {
                    try Self.writeToneFile(item.before, to: item.url)
                    let verify = try Data(contentsOf: item.url, options: .uncached)
                    if verify != item.before {
                        failedRollbackIndices.append(index)
                    }
                } catch {
                    failedRollbackIndices.append(index)
                }
            }
            let cleanIndices = Array(journals.indices).filter { !failedRollbackIndices.contains($0) }
            await journalRecorder.markFailedBestEffort(
                &journals,
                indices: cleanIndices,
                errorMessage: error.localizedDescription
            )
            await journalRecorder.markFailedBestEffort(
                &journals,
                indices: failedRollbackIndices,
                errorMessage: "Rollback failed after: \(error.localizedDescription)",
                needsManualResolution: true
            )
            if !failedRollbackIndices.isEmpty {
                throw MediaCustomizationError.rollbackFailed(
                    path: failedRollbackIndices.map { planned[$0].spec.name }.joined(separator: ", "),
                    cause: error.localizedDescription,
                    rollbackError: "Could not verify original bytes after rollback."
                )
            }
            throw error
        }

        saveCallToneSilencedHashes([:])
        return MediaTransactionReceipt(
            taskID: taskID,
            transactionIDs: journals.map(\.id),
            affectedPaths: planned.map { $0.spec.name },
            verified: true
        )
    }

    public func setCallTonesLocked(_ locked: Bool, in authorizedRoot: MediaAuthorizedRoot) async throws {
        var done: [(name: String, url: URL)] = []
        do {
            for spec in callToneSpecs {
                let url = try validatedToneURL(spec: spec, in: authorizedRoot)
                guard (try readOptionalToneFile(url)) != nil else { continue }
                try Self.setImmutableLock(locked, on: url)
                done.append((spec.name, url))
            }
        } catch {
            var stuck: [String] = []
            for entry in done {
                do { try Self.setImmutableLock(!locked, on: entry.url) }
                catch { stuck.append(entry.name) }
            }
            throw MediaCustomizationError.rollbackFailed(
                path: stuck.isEmpty ? done.map(\.name).joined(separator: ", ") : stuck.joined(separator: ", "),
                cause: error.localizedDescription,
                rollbackError: stuck.isEmpty
                    ? "Partial lock change was rolled back."
                    : "These tones kept the new lock state.")
        }
    }

    // MARK: - Private Helpers

    private func withAppDirectory<T>(
        app: MediaTargetApp,
        group: String?,
        _ body: (MediaAuthorizedRoot, AppSoundDirectory) throws -> T
    ) throws -> T {
        guard !deviceID.isEmpty, Self.validIdentifier(app.id) else {
            throw MediaCustomizationError.invalidIdentifier(app.id)
        }

        let fm = FileManager()
        let folder = storageDirectory.appendingPathComponent("AppSounds", isDirectory: true)
            .appendingPathComponent(app.id, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        let lockFD = open(
            folder.appendingPathComponent(".writer.lock").path,
            O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard lockFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(lockFD) }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        let authorizedRoot: MediaAuthorizedRoot
        if let group {
            guard let groupResolver else {
                throw MediaCustomizationError.ioFailed("No group container resolver configured for \(group).")
            }
            authorizedRoot = try groupResolver(app, group)
        } else {
            guard let containerResolver else {
                throw MediaCustomizationError.ioFailed("No app container resolver configured for \(app.id).")
            }
            authorizedRoot = try containerResolver(app)
        }

        let directory = try AppSoundDirectory(container: authorizedRoot.url)
        return try body(authorizedRoot, directory)
    }

    private func rollbackCreatedNamedSound(relativePath: String, expectedData: Data, app: MediaTargetApp) -> Bool {
        do {
            try withAppDirectory(app: app, group: nil) { _, directory in
                if try directory.exists(relativePath) {
                    let current = try directory.read(relativePath)
                    if current.data == expectedData {
                        try directory.removeAddedSound(relativePath, expected: current, app: app.id)
                    }
                }
            }
            return true
        } catch {
            return false
        }
    }

    private func rollbackReplacedSound(
        path: String,
        group: String?,
        original: AppSoundFileSnapshot,
        app: MediaTargetApp
    ) -> Bool {
        do {
            try withAppDirectory(app: app, group: group) { _, directory in
                let current = try directory.read(path)
                if current.data != original.data {
                    try directory.replace(
                        path,
                        expected: current,
                        data: original.data,
                        mode: mode_t(original.mode),
                        protection: original.protection
                    )
                }
            }
            return true
        } catch {
            return false
        }
    }

    private func rollbackRemovedAddedSound(path: String, previousData: Data, app: MediaTargetApp) -> Bool {
        let name = (path as NSString).lastPathComponent
        do {
            try withAppDirectory(app: app, group: nil) { _, directory in
                if !(try directory.exists(path)) {
                    try directory.createNamedSound(name, app: app.id, data: previousData)
                }
            }
            return true
        } catch {
            return false
        }
    }

    private func soundAssetID(appID: String, group: String?, path: String) -> String {
        if let group {
            return "media-sound:\(appID):\(group):\(path)"
        }
        return "media-sound:\(appID):\(path)"
    }

    private func callToneAssetID(scope: String, name: String) -> String {
        "media-calltone:\(scope):\(name)"
    }

    private func namedOverrideLedgerURL(appID: String) -> URL {
        storageDirectory
            .appendingPathComponent("AppSounds", isDirectory: true)
            .appendingPathComponent(appID, isDirectory: true)
            .appendingPathComponent("named-overrides.plist")
    }

    private func namedOverrideLedger(appID: String) -> Set<String> {
        let url = namedOverrideLedgerURL(appID: appID)
        guard let data = try? Data(contentsOf: url),
              let paths = try? PropertyListDecoder().decode([String].self, from: data)
        else {
            return []
        }
        return Set(paths)
    }

    private func markNamedOverrideLedger(appID: String, path: String, present: Bool) {
        var paths = namedOverrideLedger(appID: appID)
        if present {
            paths.insert(path)
        } else {
            paths.remove(path)
        }
        let url = namedOverrideLedgerURL(appID: appID)
        let fm = FileManager()
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? PropertyListEncoder().encode(Array(paths).sorted()) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func validatedToneURL(spec: CallToneSpec, in authorizedRoot: MediaAuthorizedRoot) throws -> URL {
        guard !spec.name.isEmpty,
              !spec.name.contains("/"),
              !spec.name.contains("\\"),
              !spec.name.contains("\0"),
              spec.name != ".",
              spec.name != ".."
        else {
            throw MediaCustomizationError.invalidFileName(spec.name)
        }
        let root = authorizedRoot.url.standardizedFileURL
        let rootValues = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else {
            throw MediaCustomizationError.invalidPath(root.path)
        }
        let target = root.appendingPathComponent(spec.name, isDirectory: false).standardizedFileURL
        if let attrs = try? FileManager().attributesOfItem(atPath: target.path),
           attrs[.type] as? FileAttributeType == .typeSymbolicLink {
            throw MediaCustomizationError.invalidPath(target.path)
        }
        return target
    }

    private func readOptionalToneFile(_ url: URL) throws -> Data? {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let kind = info.st_mode & S_IFMT
        if kind == S_IFDIR {
            // Another tool may replace a tone with a directory; treat as absent (Facet ToneStore behavior).
            return nil
        }
        guard kind == S_IFREG else {
            throw MediaCustomizationError.invalidPath(url.path)
        }
        guard info.st_size >= 0, info.st_size <= SoundCodec.maximumFileBytes else {
            throw MediaCustomizationError.audioLimitsExceeded("Call tone file exceeds 32 MB.")
        }
        return try Data(contentsOf: url, options: .uncached)
    }

    private func callToneBackupURL(for spec: CallToneSpec) -> URL {
        callToneBackupDirectory.appendingPathComponent(spec.name, isDirectory: false)
    }

    private func saveCallToneBackups(_ files: [(spec: CallToneSpec, url: URL, data: Data)]) throws {
        let fm = FileManager()
        try fm.createDirectory(at: callToneBackupDirectory, withIntermediateDirectories: true)

        for item in files {
            let silent = try codec.isSilent(
                item.data,
                fileExtension: item.spec.fileExtension,
                threshold: SoundCodec.silencePeakThreshold
            )
            guard !silent else { continue }
            let dest = callToneBackupURL(for: item.spec)
            if let existing = try? Data(contentsOf: dest, options: .uncached), existing == item.data {
                continue
            }
            if fm.fileExists(atPath: dest.path) {
                let previous = dest.appendingPathExtension("prev")
                try? fm.removeItem(at: previous)
                try fm.moveItem(at: dest, to: previous)
            }
            try item.data.write(to: dest, options: .atomic)
            let reread = try Data(contentsOf: dest, options: .uncached)
            guard reread == item.data else {
                throw MediaCustomizationError.backupInvalid("Backup verification failed for \(item.spec.name).")
            }
        }

        let manifest: [String: String] = [
            "device": deviceID,
            "date": ISO8601DateFormatter().string(from: Date())
        ]
        let manifestData = try PropertyListEncoder().encode(manifest)
        try manifestData.write(
            to: callToneBackupDirectory.appendingPathComponent("manifest.plist"),
            options: .atomic
        )
    }

    private func silencedHashesURL() -> URL {
        callToneBackupDirectory.appendingPathComponent("silenced-hashes.plist")
    }

    private func loadCallToneSilencedHashes() -> [String: String] {
        guard let data = try? Data(contentsOf: silencedHashesURL()),
              let dict = try? PropertyListDecoder().decode([String: String].self, from: data)
        else {
            return [:]
        }
        return dict
    }

    private func saveCallToneSilencedHashes(_ hashes: [String: String]) {
        let fm = FileManager()
        try? fm.createDirectory(at: callToneBackupDirectory, withIntermediateDirectories: true)
        guard let data = try? PropertyListEncoder().encode(hashes) else { return }
        try? data.write(to: silencedHashesURL(), options: .atomic)
    }

    private static func writeToneFile(_ data: Data, to url: URL) throws {
        // Write in place with O_NOFOLLOW + ftruncate + fsync so folders where
        // directory entry creation is restricted still succeed (matches Regitela/Facet).
        let fd = open(url.path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var closed = false
        defer { if !closed { close(fd) } }

        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw MediaCustomizationError.invalidPath(url.path)
        }
        guard ftruncate(fd, 0) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(written < 0 ? errno : EIO))
                }
                offset += written
            }
        }
        guard fsync(fd) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        closed = true
        guard close(fd) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func isImmutableLocked(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_flags & UInt32(UF_IMMUTABLE)) != 0
    }

    private static func setImmutableLock(_ locked: Bool, on url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let nextFlags = locked
            ? (info.st_flags | UInt32(UF_IMMUTABLE))
            : (info.st_flags & ~UInt32(UF_IMMUTABLE))
        guard chflags(url.path, nextFlags) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}
