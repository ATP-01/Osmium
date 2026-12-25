// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX LaunchArtworkStore.swift (GPL-3.0-only).
import Darwin
import Foundation

public actor LaunchArtworkEngine: LaunchArtworkEngineProtocol {
    public typealias ContainerResolver = @Sendable (LaunchArtworkApp) throws -> MediaAuthorizedRoot
    public typealias SlotWriteHook = @Sendable (String, Int) throws -> Void

    public static let maximumBatchBytes = 64 * 1024 * 1024

    private let storageDirectory: URL
    private let deviceID: String
    private let journalRecorder: MediaJournalRecorder
    private let containerResolver: ContainerResolver
    private let beforeSlotWrite: SlotWriteHook?

    public init(
        storageDirectory: URL,
        deviceID: String,
        journalStore: any JournalStoreProtocol,
        blobStore: (any BlobStoreProtocol)? = nil,
        containerResolver: @escaping ContainerResolver,
        beforeSlotWrite: SlotWriteHook? = nil
    ) {
        self.storageDirectory = storageDirectory.standardizedFileURL
        self.deviceID = deviceID
        self.journalRecorder = MediaJournalRecorder(journalStore: journalStore, blobStore: blobStore)
        self.containerResolver = containerResolver
        self.beforeSlotWrite = beforeSlotWrite
    }

    public func inspect(app: LaunchArtworkApp) async throws -> LaunchArtworkState {
        try withLockedDirectory(app: app) { _, directory in
            let names = try directory.names()
            var canRestore = false
            var preview: Data?
            var primaryWidth = 1
            var primaryHeight = 2
            var slots: [LaunchArtworkSlotInfo] = []

            for name in names {
                guard let file = try directory.read(name) else { continue }
                let size = try LaunchArtworkImages.dimensions(file.data)
                if preview == nil {
                    preview = LaunchArtworkImages.preview(file.data)
                    primaryWidth = size.width
                    primaryHeight = size.height
                }
                let saved = try directory.original(name)
                let modified = saved.map { $0.matches(file.data) && file.data != $0.data } ?? false
                if modified {
                    canRestore = true
                }
                slots.append(
                    LaunchArtworkSlotInfo(
                        name: name,
                        width: size.width,
                        height: size.height,
                        byteCount: file.data.count,
                        sha256: MediaDigest.sha256Hex(file.data),
                        hasBackup: saved != nil,
                        isModified: modified
                    )
                )
            }

            return LaunchArtworkState(
                count: slots.count,
                canRestore: canRestore,
                preview: preview,
                width: primaryWidth,
                height: primaryHeight,
                slots: slots
            )
        }
    }

    public func exportCurrentImage(for app: LaunchArtworkApp) async throws -> Data {
        try withLockedDirectory(app: app) { _, directory in
            for name in try directory.names() {
                if let file = try directory.read(name),
                   let png = LaunchArtworkImages.exportPNG(file.data) {
                    return png
                }
            }
            throw MediaCustomizationError.noLaunchArtworkFound
        }
    }

    public func apply(photoData: Data, to app: LaunchArtworkApp) async throws -> LaunchArtworkCommitResult {
        struct PreparedSlot {
            let name: String
            let width: Int
            let height: Int
            let before: LaunchArtworkDirectory.File
            let after: Data
        }

        let prepared: [PreparedSlot] = try withLockedDirectory(app: app) { _, directory in
            let names = try directory.names()
            guard !names.isEmpty else {
                throw MediaCustomizationError.noLaunchArtworkFound
            }

            var totalOriginal = 0
            var totalEncoded = 0
            var slots: [PreparedSlot] = []
            slots.reserveCapacity(names.count)

            for name in names {
                guard let file = try directory.read(name) else {
                    throw MediaCustomizationError.fileChanged(name)
                }
                totalOriginal += file.data.count
                guard totalOriginal <= Self.maximumBatchBytes else {
                    throw MediaCustomizationError.artworkLimitsExceeded("Original snapshot batch exceeds 64 MB.")
                }
                let size = try LaunchArtworkImages.dimensions(file.data)
                let rendered = try LaunchArtworkImages.render(photoData, width: size.width, height: size.height)
                totalEncoded += rendered.count
                guard rendered.count <= LaunchArtworkDirectory.maximumFile,
                      totalEncoded <= Self.maximumBatchBytes
                else {
                    throw MediaCustomizationError.artworkLimitsExceeded("Rendered snapshot batch exceeds limits.")
                }
                slots.append(
                    PreparedSlot(
                        name: name,
                        width: size.width,
                        height: size.height,
                        before: file,
                        after: rendered
                    )
                )
            }

            // Publish and verify every sibling backup before touching any target slot.
            for slot in slots {
                try directory.backup(slot.name, file: slot.before, replacement: slot.after)
            }
            return slots
        }

        let taskID = UUID()
        let journalSpecs = prepared.map { slot in
            MediaJournalItemSpec(
                assetID: slotAssetID(appID: app.id, slotName: slot.name),
                relativePath: slot.name,
                beforeExisted: true,
                beforeData: slot.before.data,
                afterExisted: true,
                afterData: slot.after
            )
        }
        var journals = try await journalRecorder.prepareBatch(taskID: taskID, items: journalSpecs)

        var writtenIndices: [Int] = []
        do {
            for (index, slot) in prepared.enumerated() {
                try await journalRecorder.transition(&journals[index], to: .writing)
                writtenIndices.append(index)
                try beforeSlotWrite?(slot.name, index)

                try withLockedDirectory(app: app) { _, directory in
                    try directory.replace(slot.name, expected: slot.before, data: slot.after)
                }

                try await journalRecorder.transition(&journals[index], to: .verifying)
                let reread = try withLockedDirectory(app: app) { _, directory -> Data in
                    guard let file = try directory.read(slot.name) else {
                        throw MediaCustomizationError.verificationFailed(
                            path: slot.name,
                            detail: "Slot missing after write."
                        )
                    }
                    return file.data
                }
                guard MediaDigest.sha256Hex(reread) == MediaDigest.sha256Hex(slot.after) else {
                    throw MediaCustomizationError.verificationFailed(
                        path: slot.name,
                        detail: "SHA-256 mismatch after write."
                    )
                }
                let verifiedSize = try LaunchArtworkImages.dimensions(reread)
                guard verifiedSize.width == slot.width, verifiedSize.height == slot.height else {
                    throw MediaCustomizationError.verificationFailed(
                        path: slot.name,
                        detail: "Decoded dimensions \(verifiedSize.width)x\(verifiedSize.height) did not match \(slot.width)x\(slot.height)."
                    )
                }
                try await journalRecorder.transition(&journals[index], to: .completed)
            }
        } catch {
            await journalRecorder.markRollingBackBestEffort(
                &journals,
                indices: writtenIndices,
                errorMessage: error.localizedDescription
            )
            var failedRollbackIndices: [Int] = []
            for index in writtenIndices.reversed() {
                let slot = prepared[index]
                do {
                    try withLockedDirectory(app: app) { _, directory in
                        guard let current = try directory.read(slot.name) else {
                            throw MediaCustomizationError.fileChanged(slot.name)
                        }
                        if current.data != slot.before.data {
                            try directory.replace(
                                slot.name,
                                expected: current,
                                data: slot.before.data,
                                protection: slot.before.protection,
                                mode: slot.before.mode
                            )
                        }
                        guard let verified = try directory.read(slot.name),
                              verified.data == slot.before.data
                        else {
                            throw MediaCustomizationError.verificationFailed(
                                path: slot.name,
                                detail: "Rollback verification mismatch."
                            )
                        }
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
                let failedNames = failedRollbackIndices.map { prepared[$0].name }.joined(separator: ", ")
                throw MediaCustomizationError.rollbackFailed(
                    path: failedNames,
                    cause: error.localizedDescription,
                    rollbackError: "Unable to restore original bytes for one or more launch artwork slots."
                )
            }
            throw error
        }

        let names = prepared.map(\.name)
        return LaunchArtworkCommitResult(
            updatedSlotCount: names.count,
            slotNames: names,
            receipt: MediaTransactionReceipt(
                taskID: taskID,
                transactionIDs: journals.map(\.id),
                affectedPaths: names,
                verified: true
            )
        )
    }

    public func restore(app: LaunchArtworkApp) async throws -> LaunchArtworkCommitResult {
        struct RestoreSlot {
            let name: String
            let width: Int
            let height: Int
            let before: LaunchArtworkDirectory.File
            let backup: ContainerBackupOriginals.Backup
        }

        let slots: [RestoreSlot] = try withLockedDirectory(app: app) { _, directory in
            var result: [RestoreSlot] = []
            for name in try directory.names() {
                guard let file = try directory.read(name),
                      let saved = try directory.original(name),
                      saved.matches(file.data),
                      saved.data != file.data
                else {
                    continue
                }
                let size = try LaunchArtworkImages.dimensions(saved.data)
                result.append(
                    RestoreSlot(
                        name: name,
                        width: size.width,
                        height: size.height,
                        before: file,
                        backup: saved
                    )
                )
            }
            return result
        }

        let taskID = UUID()
        guard !slots.isEmpty else {
            return LaunchArtworkCommitResult(
                updatedSlotCount: 0,
                slotNames: [],
                receipt: MediaTransactionReceipt(
                    taskID: taskID,
                    transactionIDs: [],
                    affectedPaths: [],
                    verified: true
                )
            )
        }

        let journalSpecs = slots.map { slot in
            MediaJournalItemSpec(
                assetID: slotAssetID(appID: app.id, slotName: slot.name),
                relativePath: slot.name,
                beforeExisted: true,
                beforeData: slot.before.data,
                afterExisted: true,
                afterData: slot.backup.data
            )
        }
        var journals = try await journalRecorder.prepareBatch(taskID: taskID, items: journalSpecs)
        var writtenIndices: [Int] = []

        do {
            for (index, slot) in slots.enumerated() {
                try await journalRecorder.transition(&journals[index], to: .writing)
                writtenIndices.append(index)
                try beforeSlotWrite?(slot.name, index)

                try withLockedDirectory(app: app) { _, directory in
                    try directory.replace(
                        slot.name,
                        expected: slot.before,
                        data: slot.backup.data,
                        protection: slot.backup.protection,
                        mode: slot.backup.mode
                    )
                }

                try await journalRecorder.transition(&journals[index], to: .verifying)
                let reread = try withLockedDirectory(app: app) { _, directory -> Data in
                    guard let file = try directory.read(slot.name) else {
                        throw MediaCustomizationError.verificationFailed(
                            path: slot.name,
                            detail: "Slot missing after restore."
                        )
                    }
                    return file.data
                }
                guard MediaDigest.sha256Hex(reread) == MediaDigest.sha256Hex(slot.backup.data) else {
                    throw MediaCustomizationError.verificationFailed(
                        path: slot.name,
                        detail: "Restored slot bytes did not match original backup."
                    )
                }
                let restoredSize = try LaunchArtworkImages.dimensions(reread)
                guard restoredSize.width == slot.width, restoredSize.height == slot.height else {
                    throw MediaCustomizationError.verificationFailed(
                        path: slot.name,
                        detail: "Restored dimensions mismatch."
                    )
                }
                try await journalRecorder.transition(&journals[index], to: .completed)
            }
        } catch {
            await journalRecorder.markRollingBackBestEffort(
                &journals,
                indices: writtenIndices,
                errorMessage: error.localizedDescription
            )
            var failedRollbackIndices: [Int] = []
            for index in writtenIndices.reversed() {
                let slot = slots[index]
                do {
                    try withLockedDirectory(app: app) { _, directory in
                        guard let current = try directory.read(slot.name) else {
                            throw MediaCustomizationError.fileChanged(slot.name)
                        }
                        if current.data != slot.before.data {
                            try directory.replace(
                                slot.name,
                                expected: current,
                                data: slot.before.data,
                                protection: slot.before.protection,
                                mode: slot.before.mode
                            )
                        }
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
                let names = failedRollbackIndices.map { slots[$0].name }.joined(separator: ", ")
                throw MediaCustomizationError.rollbackFailed(
                    path: names,
                    cause: error.localizedDescription,
                    rollbackError: "Unable to revert failed launch artwork restore."
                )
            }
            throw error
        }

        let names = slots.map(\.name)
        return LaunchArtworkCommitResult(
            updatedSlotCount: names.count,
            slotNames: names,
            receipt: MediaTransactionReceipt(
                taskID: taskID,
                transactionIDs: journals.map(\.id),
                affectedPaths: names,
                verified: true
            )
        )
    }

    private func withLockedDirectory<T>(
        app: LaunchArtworkApp,
        _ operation: (MediaAuthorizedRoot, LaunchArtworkDirectory) throws -> T
    ) throws -> T {
        guard !deviceID.isEmpty, LaunchArtworkDirectory.validIdentifier(app.id) else {
            throw MediaCustomizationError.invalidIdentifier(app.id)
        }
        let fm = FileManager()
        let folder = storageDirectory
            .appendingPathComponent("LaunchArtwork", isDirectory: true)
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

        let root = try containerResolver(app)
        let directory = try LaunchArtworkDirectory(container: root.url, identifier: app.id)
        return try operation(root, directory)
    }

    private func slotAssetID(appID: String, slotName: String) -> String {
        "media-launch-artwork:\(appID):\(slotName)"
    }
}
