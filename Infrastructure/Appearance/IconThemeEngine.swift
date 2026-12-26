// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (Sources/Core/IconThemeStore.swift — apply / applyBatch / restore / restoreAll).
// Integrated with caller-authorized system location access and Osmium Blob/Version/Journal stores.
import Foundation
import ImageIO

public actor IconThemeEngine: IconThemeEngineProtocol {
    private static let iconStateFileName = "IconState.plist"
    private static let desiredIconStateFileName = "DesiredIconState.plist"

    private struct LayoutBackupMetadata: Codable, Sendable {
        let iconStateBlobDigest: String
        let desiredIconStateBlobDigest: String?
        let pinnedVersionID: UUID
        let createdAt: Date
    }

    private let authorizer: any AppearanceLocationAuthorizer
    private let storageDirectory: URL
    private let recorder: AppearanceJournalRecorder
    private let beforeLayoutWriteHook: (@Sendable (String) throws -> Void)?

    private var recordsURL: URL {
        storageDirectory.appendingPathComponent("records.json")
    }

    private var thumbnailsDir: URL {
        storageDirectory.appendingPathComponent("Thumbnails", isDirectory: true)
    }

    private var layoutBackupMetaURL: URL {
        storageDirectory.appendingPathComponent("original-layout-backup.json")
    }

    public init(
        authorizer: any AppearanceLocationAuthorizer,
        storageDirectory: URL,
        persistence: AppearancePersistence,
        beforeLayoutWriteHook: (@Sendable (String) throws -> Void)? = nil
    ) {
        self.authorizer = authorizer
        self.storageDirectory = storageDirectory.standardizedFileURL
        self.recorder = AppearanceJournalRecorder(persistence: persistence)
        self.beforeLayoutWriteHook = beforeLayoutWriteHook
    }

    // MARK: - Queries

    public func scanHomeScreenApps() async throws -> [HomeScreenApp] {
        try await authorizer.withAuthorizedRoot(for: .springBoard) { root in
            let iconURL = root.appendingPathComponent(Self.iconStateFileName)
            guard let data = try AppearanceFileIO.readOptional(at: iconURL) else {
                throw AppearanceError.ioFailed("IconState.plist could not be read.")
            }
            let dict = try AppearanceFileIO.readPlistDictionary(data, at: iconURL)
            var found: [String] = []
            var seen = Set<String>()

            func collect(_ value: Any?) {
                if let str = value as? String {
                    if str.contains("."), seen.insert(str).inserted {
                        found.append(str)
                    }
                } else if let arr = value as? [Any] {
                    for item in arr { collect(item) }
                } else if let d = value as? [String: Any], let sub = d["iconLists"] {
                    collect(sub)
                }
            }

            collect(dict["buttonBar"])
            collect(dict["iconLists"])
            return found.map { HomeScreenApp(bundleID: $0, displayName: IconLayoutEngine.friendlyName(for: $0)) }
        }
    }

    public func loadRecords() async throws -> [ThemedIconRecord] {
        try readRecordsStrict()
    }

    public func hasOriginalLayoutBackup() async -> Bool {
        (try? loadLayoutBackupMetadata()) != nil
    }

    /// Batch thumbnails (stage 19): one lease for all WebClip
    /// fallbacks (never per-record acquire), aggregate retained
    /// cap; records past the cap keep honest placeholders.
    public func thumbnailData(for records: [ThemedIconRecord]) async -> [UUID: Data] {
        var result: [UUID: Data] = [:]
        var retained = 0
        var missing: [ThemedIconRecord] = []
        for record in records.prefix(256) {
            let thumbURL = thumbnailsDir.appendingPathComponent("\(record.webclipID).png")
            if let local = (try? AppearanceFileIO.readOptional(
                at: thumbURL, maxBytes: 8 * 1024 * 1024)) ?? nil,
               retained + local.count <= 64 * 1024 * 1024 {
                result[record.id] = local
                retained += local.count
            } else {
                missing.append(record)
            }
        }
        // Charge the retained budget INSIDE the lease (stage 20):
        // capping only while merging held every missing icon in
        // memory first, defeating the aggregate cap.
        let budget = 64 * 1024 * 1024 - retained
        // Immutable snapshot: the authorized-root closure is
        // concurrently-executing, so capturing the `var` itself is a
        // Swift 6 compile error.
        let missingSnapshot = missing
        guard !missingSnapshot.isEmpty, budget > 0 else { return result }
        let fallback = try? await authorizer.withAuthorizedRoot(for: .webClips) { webClipsRoot in
            var found: [(UUID, Data)] = []
            var charged = 0
            for record in missingSnapshot {
                let remaining = budget - charged
                guard remaining > 0 else { break }
                let iconURL = webClipsRoot
                    .appendingPathComponent("\(record.webclipID).webclip", isDirectory: true)
                    .appendingPathComponent("icon.png")
                if let data = (try? AppearanceFileIO.readOptional(
                    at: iconURL,
                    maxBytes: min(24 * 1024 * 1024, remaining))) ?? nil {
                    found.append((record.id, data))
                    charged += data.count
                }
            }
            return found
        }
        for (id, data) in fallback ?? [] where retained + data.count <= 64 * 1024 * 1024 {
            result[id] = data
            retained += data.count
        }
        return result
    }

    public func thumbnailData(for record: ThemedIconRecord) async throws -> Data? {
        let thumbURL = thumbnailsDir.appendingPathComponent("\(record.webclipID).png")
        if let local = try AppearanceFileIO.readOptional(
            at: thumbURL, maxBytes: 8 * 1024 * 1024) {
            return local
        }
        return try await authorizer.withAuthorizedRoot(for: .webClips) { webClipsRoot in
            let iconURL = webClipsRoot
                .appendingPathComponent("\(record.webclipID).webclip", isDirectory: true)
                .appendingPathComponent("icon.png")
            return try AppearanceFileIO.readOptional(
                at: iconURL, maxBytes: 24 * 1024 * 1024)
        }
    }

    // MARK: - Apply Single / Batch

    public func apply(
        bundleID: String,
        title: String,
        iconPNG: Data,
        hideOriginal: Bool
    ) async throws -> IconThemeApplyReceipt {
        try await recorder.withLock(assetID: AppearanceAssetIDs.springBoardLayout) {
            try await self.applyLocked(
                bundleID: bundleID,
                title: title,
                iconPNG: iconPNG,
                hideOriginal: hideOriginal
            )
        }
    }

    /// Commits each item sequentially and independently. On failure, the failing item's WebClip
    /// and layouts are rolled back while previously committed items remain intact and restorable.
    public func applyBatch(
        _ items: [IconThemeItem],
        hideOriginal: Bool
    ) async throws -> IconThemeBatchReceipt {
        guard !items.isEmpty else {
            throw AppearanceError.emptyBatch
        }
        return try await recorder.withLock(assetID: AppearanceAssetIDs.springBoardLayout) {
            var applied: [IconThemeApplyReceipt] = []
            for item in items {
                do {
                    let receipt = try await self.applyLocked(
                        bundleID: item.bundleID,
                        title: item.title,
                        iconPNG: item.iconPNG,
                        hideOriginal: hideOriginal
                    )
                    applied.append(receipt)
                } catch {
                    return IconThemeBatchReceipt(
                        applied: applied,
                        failedItem: item,
                        failureMessage: error.localizedDescription
                    )
                }
            }
            return IconThemeBatchReceipt(applied: applied)
        }
    }

    private func applyLocked(
        bundleID: String,
        title: String,
        iconPNG: Data,
        hideOriginal: Bool
    ) async throws -> IconThemeApplyReceipt {
        let cleanID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard IconLayoutEngine.validBundleID(cleanID) else {
            throw AppearanceError.invalidBundleID(bundleID)
        }
        guard !cleanTitle.isEmpty else {
            throw AppearanceError.invalidIconTitle(title)
        }
        guard !iconPNG.isEmpty,
              let imageSource = CGImageSourceCreateWithData(iconPNG as CFData, nil),
              CGImageSourceGetCount(imageSource) > 0 else {
            throw AppearanceError.invalidIconImage
        }

        try await ensureOriginalLayoutBackup()

        var records = try readRecordsStrict()
        let originalRecords = records
        let existingIndex = records.firstIndex { $0.bundleID == cleanID }
        let previous = existingIndex.map { records[$0] }
        let webclipID = previous?.webclipID ?? UUID().uuidString.replacingOccurrences(of: "-", with: "")

        let infoDict: [String: Any] = [
            "ApplicationBundleIdentifier": cleanID,
            "Title": cleanTitle,
            "FullScreen": true,
            "ClassicMode": false,
            "IconIsPrecomposed": true,
            "IconIsScreenShotBased": false,
            "RemovalDisallowed": false
            // No "URL" key at all (Samae): an empty string is opened
            // as a web page instead of launching the app.
        ]
        let infoData = try AppearanceFileIO.encodeBinaryPlist(infoDict)

        let taskID = UUID()
        let iconAssetID = AppearanceAssetIDs.iconThemeWebClip(bundleID: cleanID)

        // Capture existing WebClip state for exact rollback if anything later fails.
        let clipSnapshot = try await authorizer.withAuthorizedRoot(for: .webClips) { webClipsRoot -> (existed: Bool, origIcon: Data?, origInfo: Data?) in
            let clipDir = webClipsRoot.appendingPathComponent("\(webclipID).webclip", isDirectory: true)
            let fm = FileManager()
            let existed = fm.fileExists(atPath: clipDir.path)
            let origIcon = try AppearanceFileIO.readOptional(at: clipDir.appendingPathComponent("icon.png"))
            let origInfo = try AppearanceFileIO.readOptional(at: clipDir.appendingPathComponent("Info.plist"))
            return (existed, origIcon, origInfo)
        }

        // Capture current layout baseline for Osmium version & journal records.
        let origLayouts = try await readLiveLayouts()
        guard let origPrimary = origLayouts.first(where: { $0.fileName == Self.iconStateFileName }) else {
            throw AppearanceError.ioFailed("IconState.plist not found.")
        }

        let origPrimaryBlob = try await recorder.persistence.blobStore.store(data: origPrimary.data)
        let origClipIconBlob = try await recorder.storeOptionalBlob(clipSnapshot.origIcon)
        let newIconBlob = try await recorder.persistence.blobStore.store(data: iconPNG)
        let newInfoBlob = try await recorder.persistence.blobStore.store(data: infoData)

        let backupVersion = try await recorder.recordVersion(
            assetID: iconAssetID,
            primaryRelativePath: "\(webclipID).webclip/icon.png",
            direction: .preWriteBackup,
            taskID: taskID,
            entries: [
                VersionEntry(
                    relativePath: "\(webclipID).webclip/icon.png",
                    existed: clipSnapshot.origIcon != nil,
                    blobDigest: origClipIconBlob.digest,
                    bytes: origClipIconBlob.bytes
                ),
                VersionEntry(
                    relativePath: Self.iconStateFileName,
                    existed: true,
                    blobDigest: origPrimaryBlob.digest,
                    bytes: origPrimaryBlob.bytes
                )
            ],
            note: "Backup before theming \(cleanID)",
            pinIfFirst: true
        )

        // Compute edited layouts up-front before touching disk so malformed layouts abort cleanly.
        let plannedWrites = try await computeLayoutWrites(
            liveLayouts: origLayouts,
            bundle: cleanID,
            clip: webclipID,
            previous: previous,
            hideOriginal: hideOriginal
        )
        guard let plannedPrimary = plannedWrites.writes.first(where: { $0.fileName == Self.iconStateFileName }) else {
            throw AppearanceError.invalidLayoutStructure("Missing planned IconState.plist write.")
        }
        let nextPrimaryBlob = try await recorder.persistence.blobStore.store(data: plannedPrimary.edited)

        var journal = try await recorder.createPreparedJournal(
            taskID: taskID,
            assetID: iconAssetID,
            relativePath: "\(webclipID).webclip/icon.png",
            beforeExisted: clipSnapshot.origIcon != nil,
            beforeDigest: origClipIconBlob.digest,
            beforeBytes: origClipIconBlob.bytes,
            afterExisted: true,
            afterDigest: newIconBlob.digest,
            afterBytes: newIconBlob.bytes,
            backupVersionID: backupVersion.id
        )

        let touched = AppearanceTouchedFlags()
        let hook = beforeLayoutWriteHook

        do {
            try await recorder.transition(&journal, to: .writing)

            // Step 1: Write WebClip icon.png + Info.plist with reread verification.
            try await authorizer.withAuthorizedRoot(for: .webClips) { webClipsRoot in
                let clipDir = webClipsRoot.appendingPathComponent("\(webclipID).webclip", isDirectory: true)
                touched.mark("clip")
                try FileManager().createDirectory(at: clipDir, withIntermediateDirectories: true)
                try AppearanceFileIO.writeAtomicVerified(iconPNG, to: clipDir.appendingPathComponent("icon.png"))
                try AppearanceFileIO.writeAtomicVerified(infoData, to: clipDir.appendingPathComponent("Info.plist"))
            }

            // Step 2: Update SpringBoard layouts + save records.json atomically.
            var newRecord = ThemedIconRecord(
                id: previous?.id ?? UUID(),
                bundleID: cleanID,
                webclipID: webclipID,
                title: cleanTitle,
                hideOriginal: hideOriginal,
                createdAt: Date(),
                replacedLayouts: plannedWrites.replaced
            )

            try await authorizer.withAuthorizedRoot(for: .springBoard) { springBoardRoot in
                for write in plannedWrites.writes {
                    try hook?(write.fileName)
                    touched.mark(write.fileName)
                    let url = springBoardRoot.appendingPathComponent(write.fileName)
                    try AppearanceFileIO.writeAtomicVerified(write.edited, to: url)
                }
            }

            if let idx = existingIndex {
                records[idx] = newRecord
            } else {
                records.insert(newRecord, at: 0)
            }
            // records.json is saved after verification below, so a failed
            // write never leaves it describing a rolled-back state.

            // Step 3: Independent reread verification of WebClip + IconState.plist.
            try await recorder.transition(&journal, to: .verifying)
            let verifiedIconHash = try await authorizer.withAuthorizedRoot(for: .webClips) { webClipsRoot -> String in
                let iconURL = webClipsRoot
                    .appendingPathComponent("\(webclipID).webclip", isDirectory: true)
                    .appendingPathComponent("icon.png")
                guard let reread = try AppearanceFileIO.readOptional(at: iconURL) else {
                    throw AppearanceError.ioFailed("WebClip icon.png missing after write.")
                }
                let actual = AppearanceFileIO.sha256Hex(reread)
                guard actual == newIconBlob.digest else {
                    throw AppearanceError.ioFailed("WebClip icon.png SHA-256 mismatch after write.")
                }
                return actual
            }

            let verifiedLayoutHash = try await authorizer.withAuthorizedRoot(for: .springBoard) { springBoardRoot -> String in
                let iconStateURL = springBoardRoot.appendingPathComponent(Self.iconStateFileName)
                guard let reread = try AppearanceFileIO.readOptional(at: iconStateURL) else {
                    throw AppearanceError.ioFailed("IconState.plist missing after theme write.")
                }
                let actual = AppearanceFileIO.sha256Hex(reread)
                guard actual == nextPrimaryBlob.digest else {
                    throw AppearanceError.ioFailed("IconState.plist SHA-256 mismatch after theme write.")
                }
                return actual
            }

            touched.mark("records")
            try saveRecords(records)

            // Step 4: Save thumbnail and commit Osmium version + journal.
            try? saveThumbnail(iconPNG, webclipID: webclipID)
            let committedVersion = try await recorder.recordVersion(
                assetID: iconAssetID,
                primaryRelativePath: "\(webclipID).webclip/icon.png",
                direction: .postWriteCommit,
                taskID: taskID,
                parentVersionID: backupVersion.id,
                entries: [
                    VersionEntry(
                        relativePath: "\(webclipID).webclip/icon.png",
                        existed: true,
                        blobDigest: newIconBlob.digest,
                        bytes: newIconBlob.bytes
                    ),
                    VersionEntry(
                        relativePath: "\(webclipID).webclip/Info.plist",
                        existed: true,
                        blobDigest: newInfoBlob.digest,
                        bytes: newInfoBlob.bytes
                    ),
                    VersionEntry(
                        relativePath: Self.iconStateFileName,
                        existed: true,
                        blobDigest: nextPrimaryBlob.digest,
                        bytes: nextPrimaryBlob.bytes
                    )
                ],
                note: "Applied custom icon for \(cleanID)"
            )
            try await recorder.transition(&journal, to: .completed)
            newRecord.replacedLayouts = plannedWrites.replaced

            return IconThemeApplyReceipt(
                record: newRecord,
                transactionID: journal.id,
                backupVersionID: backupVersion.id,
                committedVersionID: committedVersion.id,
                verifiedIconSHA256: verifiedIconHash,
                verifiedIconStateSHA256: verifiedLayoutHash
            )
        } catch {
            try? await recorder.transition(&journal, to: .rollingBack, errorMessage: error.localizedDescription)
            var rollbackFailed = false

            do {
                let toRestore = Array(
                    plannedWrites.writes.reversed().filter { touched.contains($0.fileName) }
                )
                if !toRestore.isEmpty {
                    try await authorizer.withAuthorizedRoot(for: .springBoard) { springBoardRoot in
                        for write in toRestore {
                            let url = springBoardRoot.appendingPathComponent(write.fileName)
                            try AppearanceFileIO.writeAtomicVerified(write.original, to: url)
                        }
                    }
                }
            } catch {
                rollbackFailed = true
            }

            if touched.contains("clip") {
                do {
                    try await authorizer.withAuthorizedRoot(for: .webClips) { webClipsRoot in
                        let clipDir = webClipsRoot.appendingPathComponent("\(webclipID).webclip", isDirectory: true)
                        if clipSnapshot.existed {
                            let pairs: [(String, Data?)] = [
                                ("icon.png", clipSnapshot.origIcon),
                                ("Info.plist", clipSnapshot.origInfo)
                            ]
                            for (name, originalData) in pairs {
                                let url = clipDir.appendingPathComponent(name)
                                if let originalData {
                                    try AppearanceFileIO.writeAtomicVerified(originalData, to: url)
                                } else {
                                    try AppearanceFileIO.removeIfPresent(at: url)
                                }
                            }
                        } else {
                            try AppearanceFileIO.removeIfPresent(at: clipDir)
                        }
                    }
                } catch {
                    rollbackFailed = true
                }
            }

            if touched.contains("records") {
                do { try saveRecords(originalRecords) } catch { rollbackFailed = true }
            }

            try? await recorder.transition(
                &journal,
                to: .failed,
                needsManualResolution: rollbackFailed,
                errorMessage: rollbackFailed ? "Rollback incomplete after: \(error.localizedDescription)" : error.localizedDescription
            )
            if rollbackFailed {
                throw AppearanceError.ioFailed(
                    "Rollback incomplete; icon state may be partially applied. Original error: \(error.localizedDescription)")
            }
            throw error
        }
    }

    // MARK: - Restore Single / All

    public func restore(_ record: ThemedIconRecord) async throws {
        try await recorder.withLock(assetID: AppearanceAssetIDs.springBoardLayout) {
            try await self.restoreLocked(record)
        }
    }

    private func restoreLocked(_ record: ThemedIconRecord) async throws {
        var records = try readRecordsStrict()
        guard let current = records.first(where: { $0.id == record.id && $0.webclipID == record.webclipID }) else {
            throw AppearanceError.iconThemeRecordNotFound(record.id)
        }

        let liveLayouts = try await readLiveLayouts()
        guard let origPrimary = liveLayouts.first(where: { $0.fileName == Self.iconStateFileName }) else {
            throw AppearanceError.ioFailed("IconState.plist not found.")
        }
        let planned = try await computeLayoutWrites(
            liveLayouts: liveLayouts,
            bundle: current.bundleID,
            clip: current.webclipID,
            previous: current,
            hideOriginal: nil
        )
        guard let nextPrimary = planned.writes.first(where: { $0.fileName == Self.iconStateFileName }) else {
            throw AppearanceError.invalidLayoutStructure("Missing planned IconState.plist restore.")
        }

        let taskID = UUID()
        let assetID = AppearanceAssetIDs.iconThemeWebClip(bundleID: current.bundleID)
        let beforeBlob = try await recorder.persistence.blobStore.store(data: origPrimary.data)
        let afterBlob = try await recorder.persistence.blobStore.store(data: nextPrimary.edited)

        let backupVersion = try await recorder.recordVersion(
            assetID: assetID,
            primaryRelativePath: Self.iconStateFileName,
            direction: .preRestoreBackup,
            taskID: taskID,
            entries: [
                VersionEntry(
                    relativePath: Self.iconStateFileName,
                    existed: true,
                    blobDigest: beforeBlob.digest,
                    bytes: beforeBlob.bytes
                )
            ],
            note: "Pre-restore backup for \(current.bundleID)"
        )

        var journal = try await recorder.createPreparedJournal(
            taskID: taskID,
            assetID: assetID,
            relativePath: Self.iconStateFileName,
            beforeExisted: true,
            beforeDigest: beforeBlob.digest,
            beforeBytes: beforeBlob.bytes,
            afterExisted: true,
            afterDigest: afterBlob.digest,
            afterBytes: afterBlob.bytes,
            backupVersionID: backupVersion.id
        )

        // Snapshot the clip before removal so rollback can restore it.
        let clipSnapshot = try await authorizer.withAuthorizedRoot(for: .webClips) { webClipsRoot -> (icon: Data?, info: Data?) in
            let clipDir = webClipsRoot.appendingPathComponent("\(current.webclipID).webclip", isDirectory: true)
            return (
                try AppearanceFileIO.readOptional(at: clipDir.appendingPathComponent("icon.png")),
                try AppearanceFileIO.readOptional(at: clipDir.appendingPathComponent("Info.plist"))
            )
        }
        let originalRecords = records
        let touched = AppearanceTouchedFlags()
        do {
            try await recorder.transition(&journal, to: .writing)
            try await authorizer.withAuthorizedRoot(for: .springBoard) { springBoardRoot in
                for write in planned.writes {
                    touched.mark(write.fileName)
                    try AppearanceFileIO.writeAtomicVerified(
                        write.edited,
                        to: springBoardRoot.appendingPathComponent(write.fileName)
                    )
                }
            }

            // Remove ONLY this managed WebClip directory, leaving all neighboring WebClips untouched.
            touched.mark("clip")
            try await authorizer.withAuthorizedRoot(for: .webClips) { webClipsRoot in
                let clipDir = webClipsRoot.appendingPathComponent("\(current.webclipID).webclip", isDirectory: true)
                try AppearanceFileIO.removeIfPresent(at: clipDir)
            }

            try await recorder.transition(&journal, to: .verifying)
            // Independent reread before records.json moves.
            try await authorizer.withAuthorizedRoot(for: .springBoard) { springBoardRoot in
                let url = springBoardRoot.appendingPathComponent(Self.iconStateFileName)
                guard let reread = try AppearanceFileIO.readOptional(at: url),
                      AppearanceFileIO.sha256Hex(reread) == afterBlob.digest
                else {
                    throw AppearanceError.ioFailed("IconState.plist verification mismatch after restore.")
                }
            }
            records.removeAll { $0.id == current.id }
            touched.mark("records")
            try saveRecords(records)
            removeThumbnail(webclipID: current.webclipID)
            _ = try await recorder.recordVersion(
                assetID: assetID,
                primaryRelativePath: Self.iconStateFileName,
                direction: .restoreCommit,
                taskID: taskID,
                parentVersionID: backupVersion.id,
                entries: [
                    VersionEntry(
                        relativePath: Self.iconStateFileName,
                        existed: true,
                        blobDigest: afterBlob.digest,
                        bytes: afterBlob.bytes
                    )
                ],
                note: "Restored single themed icon \(current.bundleID)"
            )
            try await recorder.transition(&journal, to: .completed)
        } catch {
            try? await recorder.transition(&journal, to: .rollingBack, errorMessage: error.localizedDescription)
            var rollbackFailed = false
            do {
                let toRestore = Array(
                    planned.writes.reversed().filter { touched.contains($0.fileName) }
                )
                if !toRestore.isEmpty {
                    try await authorizer.withAuthorizedRoot(for: .springBoard) { springBoardRoot in
                        for write in toRestore {
                            try AppearanceFileIO.writeAtomicVerified(
                                write.original,
                                to: springBoardRoot.appendingPathComponent(write.fileName)
                            )
                        }
                    }
                }
                if touched.contains("clip"), clipSnapshot.icon != nil || clipSnapshot.info != nil {
                    try await authorizer.withAuthorizedRoot(for: .webClips) { webClipsRoot in
                        let clipDir = webClipsRoot.appendingPathComponent("\(current.webclipID).webclip", isDirectory: true)
                        try FileManager().createDirectory(at: clipDir, withIntermediateDirectories: true)
                        if let icon = clipSnapshot.icon {
                            try AppearanceFileIO.writeAtomicVerified(icon, to: clipDir.appendingPathComponent("icon.png"))
                        }
                        if let info = clipSnapshot.info {
                            try AppearanceFileIO.writeAtomicVerified(info, to: clipDir.appendingPathComponent("Info.plist"))
                        }
                    }
                }
                if touched.contains("records") {
                    try saveRecords(originalRecords)
                }
            } catch {
                rollbackFailed = true
            }
            try? await recorder.transition(
                &journal,
                to: .failed,
                needsManualResolution: rollbackFailed,
                errorMessage: rollbackFailed ? "Rollback incomplete after: \(error.localizedDescription)" : error.localizedDescription
            )
            if rollbackFailed {
                throw AppearanceError.ioFailed(
                    "Rollback incomplete; icon state may be partially applied. Original error: \(error.localizedDescription)")
            }
            throw error
        }
    }

    public func restoreAll(mode: IconThemeRestoreMode = .originalLayout) async throws {
        try await recorder.withLock(assetID: AppearanceAssetIDs.springBoardLayout) {
            switch mode {
            case .originalLayout:
                try await self.restoreAllToOriginalLayoutLocked()
            case .removeClipsPreservingCurrentLayout:
                // The nonisolated lock closure requires `await` for actor-isolated members.
                let currentRecords = try await self.readRecordsStrict()
                for record in currentRecords {
                    try await self.restoreLocked(record)
                }
            }
        }
    }

    private func restoreAllToOriginalLayoutLocked() async throws {
        let records = try readRecordsStrict()
        guard let meta = try loadLayoutBackupMetadata() else {
            throw AppearanceError.originalBackupMissing
        }

        // Validate both original snapshots BEFORE modifying layouts or removing any WebClips.
        let primaryData = try await recorder.persistence.blobStore.read(digest: meta.iconStateBlobDigest)
        _ = try AppearanceFileIO.readPlistDictionary(primaryData, at: URL(fileURLWithPath: Self.iconStateFileName))

        let desiredData: Data?
        if let desiredDigest = meta.desiredIconStateBlobDigest {
            let loaded = try await recorder.persistence.blobStore.read(digest: desiredDigest)
            _ = try AppearanceFileIO.readPlistDictionary(loaded, at: URL(fileURLWithPath: Self.desiredIconStateFileName))
            desiredData = loaded
        } else {
            desiredData = nil
        }

        let liveLayouts = try await readLiveLayouts()
        let currentPrimary = liveLayouts.first(where: { $0.fileName == Self.iconStateFileName })?.data
        let currentDesired = liveLayouts.first(where: { $0.fileName == Self.desiredIconStateFileName })?.data

        let taskID = UUID()
        let beforeBlob = try await recorder.storeOptionalBlob(currentPrimary)
        let beforeDesiredBlob = try await recorder.storeOptionalBlob(currentDesired)
        let targetBlob = try await recorder.persistence.blobStore.store(data: primaryData)
        let targetDesiredBlob = try await recorder.storeOptionalBlob(desiredData)

        // Snapshot managed clips so rollback can restore them.
        let clipSnapshots = try await authorizer.withAuthorizedRoot(for: .webClips) { webClipsRoot -> [String: (icon: Data?, info: Data?)] in
            var result: [String: (icon: Data?, info: Data?)] = [:]
            for rec in records {
                let clipDir = webClipsRoot.appendingPathComponent("\(rec.webclipID).webclip", isDirectory: true)
                result[rec.webclipID] = (
                    try AppearanceFileIO.readOptional(at: clipDir.appendingPathComponent("icon.png")),
                    try AppearanceFileIO.readOptional(at: clipDir.appendingPathComponent("Info.plist"))
                )
            }
            return result
        }

        let backupVersion = try await recorder.recordVersion(
            assetID: AppearanceAssetIDs.iconThemeCatalog,
            primaryRelativePath: Self.iconStateFileName,
            direction: .preRestoreBackup,
            taskID: taskID,
            entries: [
                VersionEntry(
                    relativePath: Self.iconStateFileName,
                    existed: currentPrimary != nil,
                    blobDigest: beforeBlob.digest,
                    bytes: beforeBlob.bytes
                ),
                VersionEntry(
                    relativePath: Self.desiredIconStateFileName,
                    existed: currentDesired != nil,
                    blobDigest: beforeDesiredBlob.digest,
                    bytes: beforeDesiredBlob.bytes
                )
            ],
            note: "Pre-restoreAll backup"
        )

        var journal = try await recorder.createPreparedJournal(
            taskID: taskID,
            assetID: AppearanceAssetIDs.iconThemeCatalog,
            relativePath: Self.iconStateFileName,
            beforeExisted: currentPrimary != nil,
            beforeDigest: beforeBlob.digest,
            beforeBytes: beforeBlob.bytes,
            afterExisted: true,
            afterDigest: targetBlob.digest,
            afterBytes: targetBlob.bytes,
            backupVersionID: backupVersion.id
        )

        let touched = AppearanceTouchedFlags()
        do {
            try await recorder.transition(&journal, to: .writing)

            try await authorizer.withAuthorizedRoot(for: .springBoard) { springBoardRoot in
                let primaryURL = springBoardRoot.appendingPathComponent(Self.iconStateFileName)
                let desiredURL = springBoardRoot.appendingPathComponent(Self.desiredIconStateFileName)
                touched.mark(Self.iconStateFileName)
                try AppearanceFileIO.writeAtomicVerified(primaryData, to: primaryURL)
                if let desiredData {
                    touched.mark(Self.desiredIconStateFileName)
                    try AppearanceFileIO.writeAtomicVerified(desiredData, to: desiredURL)
                } else if currentDesired != nil {
                    // Baseline had no DesiredIconState; one created since
                    // must not survive a restore-original.
                    touched.mark(Self.desiredIconStateFileName)
                    try AppearanceFileIO.removeIfPresent(at: desiredURL)
                }
            }

            // Remove ONLY WebClips managed by IconThemeEngine; never touch pre-existing neighbor WebClips.
            try await authorizer.withAuthorizedRoot(for: .webClips) { webClipsRoot in
                for rec in records {
                    touched.mark("clip:\(rec.webclipID)")
                    let clipDir = webClipsRoot.appendingPathComponent("\(rec.webclipID).webclip", isDirectory: true)
                    try AppearanceFileIO.removeIfPresent(at: clipDir)
                }
            }

            try await recorder.transition(&journal, to: .verifying)
            // Independent reread before records/metadata move.
            try await authorizer.withAuthorizedRoot(for: .springBoard) { springBoardRoot in
                let primaryURL = springBoardRoot.appendingPathComponent(Self.iconStateFileName)
                guard let reread = try AppearanceFileIO.readOptional(at: primaryURL),
                      AppearanceFileIO.sha256Hex(reread) == targetBlob.digest
                else {
                    throw AppearanceError.ioFailed("IconState.plist verification mismatch after restore-all.")
                }
                let desiredURL = springBoardRoot.appendingPathComponent(Self.desiredIconStateFileName)
                let rereadDesired = try AppearanceFileIO.readOptional(at: desiredURL)
                if desiredData == nil {
                    guard rereadDesired == nil || currentDesired == nil else {
                        throw AppearanceError.ioFailed("DesiredIconState.plist still present after restore-all.")
                    }
                } else {
                    guard let rereadDesired,
                          AppearanceFileIO.sha256Hex(rereadDesired) == targetDesiredBlob.digest
                    else {
                        throw AppearanceError.ioFailed("DesiredIconState.plist verification mismatch after restore-all.")
                    }
                }
            }

            for rec in records {
                removeThumbnail(webclipID: rec.webclipID)
            }
            touched.mark("records")
            try saveRecords([])
            try AppearanceFileIO.removeIfPresent(at: layoutBackupMetaURL)
            _ = try await recorder.recordVersion(
                assetID: AppearanceAssetIDs.iconThemeCatalog,
                primaryRelativePath: Self.iconStateFileName,
                direction: .restoreCommit,
                taskID: taskID,
                parentVersionID: backupVersion.id,
                entries: [
                    VersionEntry(
                        relativePath: Self.iconStateFileName,
                        existed: true,
                        blobDigest: targetBlob.digest,
                        bytes: targetBlob.bytes
                    ),
                    VersionEntry(
                        relativePath: Self.desiredIconStateFileName,
                        existed: desiredData != nil,
                        blobDigest: targetDesiredBlob.digest,
                        bytes: targetDesiredBlob.bytes
                    )
                ],
                note: "Restored original layout and removed \(records.count) managed WebClip(s)"
            )
            try await recorder.transition(&journal, to: .completed)
        } catch {
            try? await recorder.transition(&journal, to: .rollingBack, errorMessage: error.localizedDescription)
            var rollbackFailed = false
            do {
                if touched.contains(Self.iconStateFileName) || touched.contains(Self.desiredIconStateFileName) {
                    try await authorizer.withAuthorizedRoot(for: .springBoard) { springBoardRoot in
                        if touched.contains(Self.iconStateFileName), let currentPrimary {
                            try AppearanceFileIO.writeAtomicVerified(
                                currentPrimary,
                                to: springBoardRoot.appendingPathComponent(Self.iconStateFileName)
                            )
                        }
                        if touched.contains(Self.desiredIconStateFileName) {
                            let desiredURL = springBoardRoot.appendingPathComponent(Self.desiredIconStateFileName)
                            if let currentDesired {
                                try AppearanceFileIO.writeAtomicVerified(currentDesired, to: desiredURL)
                            } else {
                                try AppearanceFileIO.removeIfPresent(at: desiredURL)
                            }
                        }
                    }
                }
                let touchedClips = records.filter { touched.contains("clip:\($0.webclipID)") }
                if !touchedClips.isEmpty {
                    try await authorizer.withAuthorizedRoot(for: .webClips) { webClipsRoot in
                        for rec in touchedClips {
                            guard let snapshot = clipSnapshots[rec.webclipID],
                                  snapshot.icon != nil || snapshot.info != nil
                            else { continue }
                            let clipDir = webClipsRoot.appendingPathComponent("\(rec.webclipID).webclip", isDirectory: true)
                            try FileManager().createDirectory(at: clipDir, withIntermediateDirectories: true)
                            if let icon = snapshot.icon {
                                try AppearanceFileIO.writeAtomicVerified(icon, to: clipDir.appendingPathComponent("icon.png"))
                            }
                            if let info = snapshot.info {
                                try AppearanceFileIO.writeAtomicVerified(info, to: clipDir.appendingPathComponent("Info.plist"))
                            }
                        }
                    }
                }
                if touched.contains("records") {
                    try saveRecords(records)
                }
            } catch {
                rollbackFailed = true
            }
            try? await recorder.transition(
                &journal,
                to: .failed,
                needsManualResolution: rollbackFailed,
                errorMessage: rollbackFailed ? "Rollback incomplete after: \(error.localizedDescription)" : error.localizedDescription
            )
            if rollbackFailed {
                throw AppearanceError.ioFailed(
                    "Rollback incomplete; icon state may be partially applied. Original error: \(error.localizedDescription)")
            }
            throw error
        }
    }

    // MARK: - Internal Layout & Record Helpers

    private struct LiveLayoutFile: Sendable {
        let fileName: String
        let data: Data
    }

    private struct PlannedLayoutWrite: Sendable {
        let fileName: String
        let original: Data
        let edited: Data
    }

    private func readLiveLayouts() async throws -> [LiveLayoutFile] {
        try await authorizer.withAuthorizedRoot(for: .springBoard) { root in
            var result: [LiveLayoutFile] = []
            for fileName in [Self.iconStateFileName, Self.desiredIconStateFileName] {
                let url = root.appendingPathComponent(fileName)
                guard let data = try AppearanceFileIO.readOptional(at: url) else {
                    if fileName == Self.iconStateFileName {
                        throw AppearanceError.ioFailed("IconState.plist not found.")
                    }
                    continue
                }
                _ = try AppearanceFileIO.readPlistDictionary(data, at: url)
                result.append(LiveLayoutFile(fileName: fileName, data: data))
            }
            return result
        }
    }

    private func ensureOriginalLayoutBackup() async throws {
        if let existing = try loadLayoutBackupMetadata() {
            // Verify existing pinned backup blobs are intact.
            let primaryData = try await recorder.persistence.blobStore.read(digest: existing.iconStateBlobDigest)
            _ = try AppearanceFileIO.readPlistDictionary(primaryData, at: URL(fileURLWithPath: Self.iconStateFileName))
            if let desiredDigest = existing.desiredIconStateBlobDigest {
                let desiredData = try await recorder.persistence.blobStore.read(digest: desiredDigest)
                _ = try AppearanceFileIO.readPlistDictionary(desiredData, at: URL(fileURLWithPath: Self.desiredIconStateFileName))
            }
            return
        }

        let live = try await readLiveLayouts()
        guard let primary = live.first(where: { $0.fileName == Self.iconStateFileName }) else {
            throw AppearanceError.ioFailed("IconState.plist not found.")
        }
        let desired = live.first(where: { $0.fileName == Self.desiredIconStateFileName })

        let primaryBlob = try await recorder.persistence.blobStore.store(data: primary.data)
        let desiredBlob = try await recorder.storeOptionalBlob(desired?.data)

        var entries = [
            VersionEntry(
                relativePath: Self.iconStateFileName,
                existed: true,
                blobDigest: primaryBlob.digest,
                bytes: primaryBlob.bytes
            )
        ]
        if desired != nil {
            entries.append(
                VersionEntry(
                    relativePath: Self.desiredIconStateFileName,
                    existed: true,
                    blobDigest: desiredBlob.digest,
                    bytes: desiredBlob.bytes
                )
            )
        }

        let version = try await recorder.recordVersion(
            assetID: AppearanceAssetIDs.iconThemeCatalog,
            primaryRelativePath: Self.iconStateFileName,
            direction: .preWriteBackup,
            taskID: UUID(),
            entries: entries,
            note: "Initial IconState baseline before Icon Theme edits",
            pinIfFirst: true
        )

        let meta = LayoutBackupMetadata(
            iconStateBlobDigest: primaryBlob.digest,
            desiredIconStateBlobDigest: desiredBlob.digest,
            pinnedVersionID: version.id,
            createdAt: Date()
        )
        let encoded = try AppearanceFileIO.makeJSONEncoder().encode(meta)
        try AppearanceFileIO.writeAtomicVerified(encoded, to: layoutBackupMetaURL)
    }

    private func computeLayoutWrites(
        liveLayouts: [LiveLayoutFile],
        bundle: String,
        clip: String,
        previous: ThemedIconRecord?,
        hideOriginal: Bool?
    ) async throws -> (replaced: [String], writes: [PlannedLayoutWrite]) {
        let backupMeta = try loadLayoutBackupMetadata()
        let backupPrimaryData: Data?
        let backupDesiredData: Data?
        if let backupMeta {
            backupPrimaryData = try? await recorder.persistence.blobStore.read(digest: backupMeta.iconStateBlobDigest)
            if let desiredDigest = backupMeta.desiredIconStateBlobDigest {
                backupDesiredData = try? await recorder.persistence.blobStore.read(digest: desiredDigest)
            } else {
                backupDesiredData = nil
            }
        } else {
            backupPrimaryData = nil
            backupDesiredData = nil
        }

        var replaced: [String] = []
        var writes: [PlannedLayoutWrite] = []
        for layoutFile in liveLayouts {
            let url = URL(fileURLWithPath: layoutFile.fileName)
            var edited = try AppearanceFileIO.readPlistDictionary(layoutFile.data, at: url)
            let displaced: Bool
            if let known = previous?.replacedLayouts {
                displaced = known.contains(layoutFile.fileName)
            } else if previous?.hideOriginal == true {
                let snapBytes = (layoutFile.fileName == Self.iconStateFileName) ? backupPrimaryData : backupDesiredData
                if let snapBytes, let snapDict = try? AppearanceFileIO.readPlistDictionary(snapBytes, at: url) {
                    displaced = IconLayoutEngine.contains(bundle, in: snapDict)
                } else {
                    displaced = true
                }
            } else {
                displaced = false
            }

            if IconLayoutEngine.update(
                &edited,
                bundle: bundle,
                clip: clip,
                wasReplaced: displaced,
                hideOriginal: hideOriginal
            ) {
                replaced.append(layoutFile.fileName)
            }

            let bytes = try AppearanceFileIO.encodeBinaryPlist(edited)
            let verified = try AppearanceFileIO.readPlistDictionary(bytes, at: url)
            guard let lists = verified["iconLists"] as? [Any], !lists.isEmpty else {
                throw AppearanceError.invalidLayoutStructure("IconState preflight check rejected malformed layout.")
            }
            writes.append(PlannedLayoutWrite(fileName: layoutFile.fileName, original: layoutFile.data, edited: bytes))
        }
        return (replaced, writes)
    }

    /// Strict read: a corrupt or unreadable `records.json` throws instead of silently returning `[]`.
    private func readRecordsStrict() throws -> [ThemedIconRecord] {
        guard let data = try AppearanceFileIO.readOptional(at: recordsURL) else {
            return []
        }
        let list = try AppearanceFileIO.makeJSONDecoder().decode([ThemedIconRecord].self, from: data)
        guard list.allSatisfy({ !$0.webclipID.isEmpty && !$0.webclipID.contains("/") && !$0.webclipID.contains("..") }) else {
            throw AppearanceError.corruptFile("records.json contains an unsafe webclipID.")
        }
        return list.sorted { $0.createdAt > $1.createdAt }
    }

    private func saveRecords(_ records: [ThemedIconRecord]) throws {
        let data = try AppearanceFileIO.makeJSONEncoder().encode(records)
        try AppearanceFileIO.writeAtomicVerified(data, to: recordsURL)
    }

    private func saveThumbnail(_ pngData: Data, webclipID: String) throws {
        let url = thumbnailsDir.appendingPathComponent("\(webclipID).png")
        try AppearanceFileIO.writeAtomicVerified(pngData, to: url)
    }

    private func removeThumbnail(webclipID: String) {
        let url = thumbnailsDir.appendingPathComponent("\(webclipID).png")
        try? AppearanceFileIO.removeIfPresent(at: url)
    }

    private func loadLayoutBackupMetadata() throws -> LayoutBackupMetadata? {
        guard let data = try AppearanceFileIO.readOptional(at: layoutBackupMetaURL) else {
            return nil
        }
        return try AppearanceFileIO.makeJSONDecoder().decode(LayoutBackupMetadata.self, from: data)
    }
}
