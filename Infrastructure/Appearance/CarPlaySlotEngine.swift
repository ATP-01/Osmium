// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (Sources/Core/CarPlayWallpaperStore.swift — CarCanvas architecture).
// Adds multi-slot pre-render validation, Osmium Blob/Version/Journal composition, and
// ownership-safe reverse rollback when any slot fails mid-batch.
import CoreGraphics
import Darwin
import Foundation
import ImageIO

public actor CarPlaySlotEngine: CarPlaySlotEngineProtocol {
    public static let bundleID = "com.apple.CarPlayWallpaper"
    public static let cacheRelativePath = "Library/Caches/MappedImageCache/com.apple.CarPlayApp.wallpaper-images"
    private static let filePattern = #"^CARWallpaper[A-Za-z]+-(Dark|Light)(-\d+)?\.cpbitmap$"#

    private let authorizer: any AppearanceLocationAuthorizer
    private let storageDirectory: URL
    private let recorder: AppearanceJournalRecorder
    private let useSystemCodec: Bool
    private let beforeSlotWriteHook: (@Sendable (String, Int) throws -> Void)?

    private var backupDirectory: URL {
        storageDirectory.appendingPathComponent("Backups", isDirectory: true)
    }

    public init(
        authorizer: any AppearanceLocationAuthorizer,
        storageDirectory: URL,
        persistence: AppearancePersistence,
        useSystemCodec: Bool = true,
        beforeSlotWriteHook: (@Sendable (String, Int) throws -> Void)? = nil
    ) {
        self.authorizer = authorizer
        self.storageDirectory = storageDirectory.standardizedFileURL
        self.recorder = AppearanceJournalRecorder(persistence: persistence)
        self.useSystemCodec = useSystemCodec
        self.beforeSlotWriteHook = beforeSlotWriteHook
    }

    // MARK: - Discovery & Non-Mutating Preview

    public func listSlots() async throws -> [CarPlaySlot] {
        let backupDir = backupDirectory
        do {
            return try await authorizer.withAuthorizedRoot(for: .carPlayWallpaperCache) { cacheDir in
                guard let regex = try? NSRegularExpression(pattern: Self.filePattern) else {
                    throw AppearanceError.ioFailed("CarPlay slot pattern invalid")
                }
                let fm = FileManager()
                let names: [String]
                do {
                    names = try fm.contentsOfDirectory(atPath: cacheDir.path).sorted()
                } catch let error as NSError
                    where error.domain == NSCocoaErrorDomain
                        && error.code == NSFileReadNoSuchFileError {
                    // Never used CarPlay wallpapers: the cache folder
                    // simply does not exist yet. That is a normal empty
                    // state, not a failure. Permission/read errors still
                    // throw and surface honestly.
                    return []
                }
                var slots: [CarPlaySlot] = []
                var listingReadBudget = 256 * 1024 * 1024
                for name in names {
                    let range = NSRange(name.startIndex..., in: name)
                    guard regex.firstMatch(in: name, range: range) != nil else { continue }
                    let fileURL = cacheDir.appendingPathComponent(name)
                    var st = stat()
                    if lstat(fileURL.path, &st) != 0 {
                        // Vanished between listing and stat: skip.
                        // Anything else (permission shape) must not
                        // collapse into the "never used" empty state.
                        if errno == ENOENT { continue }
                        throw AppearanceError.ioFailed(
                            "CarPlay slot stat failed: \(name) errno \(errno)")
                    }
                    guard (st.st_mode & S_IFMT) == S_IFREG else { continue }
                    let appearance: CarPlayAppearance =
                        name.contains("-Dark") ? .dark : (name.contains("-Light") ? .light : .unknown)
                    var width: Int?
                    var height: Int?
                    // Pixel size only: never load an oversized slot
                    // file in full during listing (stage 9).
                    if st.st_size <= 64 * 1024 * 1024,
                       Int(st.st_size) <= listingReadBudget,
                       let raw = try? AppearanceFileIO.readOptional(at: fileURL, maxBytes: 64 * 1024 * 1024) {
                        // Charge actual bytes read whether or not the
                        // header parses (stage 19): corrupt pattern
                        // files must not read unbounded inside the lease.
                        listingReadBudget -= raw.count
                        if let size = CPBitmapTemplate.pixelSize(raw) {
                            width = Int(size.width)
                            height = Int(size.height)
                        }
                    }
                    let hasBackup = fm.fileExists(atPath: backupDir.appendingPathComponent(name).path)
                    guard slots.count < 64 else { break }
                    slots.append(
                        CarPlaySlot(
                            fileName: name,
                            appearance: appearance,
                            bytes: Int(st.st_size),
                            width: width,
                            height: height,
                            hasBackup: hasBackup
                        )
                    )
                }
                return slots
            }
        } catch AppearanceError.carPlayCacheNotFound {
            // Container/cache absent = never used CarPlay wallpapers.
            return []
        }
    }

    /// Pure preview: renders `imageData` into `slotFileName`'s exact geometry and returns PNG bytes.
    /// Does NOT write any cache file, backup, version, or journal.
    public func renderPreviewPNG(
        imageData: Data,
        for slotFileName: String,
        order: CarPlayChannelOrder = .bgra
    ) async throws -> Data {
        let safeName = try validatedSlotFileName(slotFileName)
        let original = try await authorizer.withAuthorizedRoot(for: .carPlayWallpaperCache) { cacheDir -> Data in
            let fileURL = cacheDir.appendingPathComponent(safeName)
            guard let data = try AppearanceFileIO.readOptional(at: fileURL, maxBytes: 64 * 1024 * 1024), !data.isEmpty else {
                throw AppearanceError.carPlayCacheNotFound
            }
            return data
        }
        let template = try CPBitmapTemplate.parse(original)
        let targetSize = CGSize(width: CGFloat(template.width), height: CGFloat(template.height))
        guard let fitted = Self.decodeAndFitImage(imageData, fitting: targetSize) else {
            throw AppearanceError.cpBitmapRenderFailed
        }
        let rendered = try template.render(image: fitted, order: order)
        let renderedTemplate = try CPBitmapTemplate.parse(rendered)
        guard let previewCG = renderedTemplate.previewImage(order: order) else {
            throw AppearanceError.cpBitmapRenderFailed
        }
        return try CPBitmapTemplate.encodePNG(from: previewCG)
    }

    // MARK: - Multi-Slot Transactional Apply with Per-Slot Interrupted Rollback

    private struct PreparedSlotWrite: Sendable {
        let fileName: String
        let originalData: Data
        let payloadData: Data
        let width: Int
        let height: Int
    }

    private struct AppliedSlotState: Sendable {
        let prepared: PreparedSlotWrite
        let outcome: CarPlaySlotApplyOutcome
        var journal: WriteTransactionJournal
    }

    public func apply(
        imageData: Data,
        to scope: CarPlaySlotScope,
        order: CarPlayChannelOrder = .bgra
    ) async throws -> CarPlayBatchApplyReceipt {
        let allSlots = try await listSlots()
        let selectedSlots = try resolveSlots(allSlots, scope: scope)
        guard !selectedSlots.isEmpty else {
            throw AppearanceError.carPlayCacheNotFound
        }

        // Phase 1: Read originals and pre-render/validate EVERY slot in memory BEFORE mutating disk.
        let useSystem = useSystemCodec
        let preparedWrites: [PreparedSlotWrite] = try await authorizer.withAuthorizedRoot(
            for: .carPlayWallpaperCache
        ) { cacheDir in
            // Aggregate bound (stage 18): many pattern-matching
            // files must not load unbounded originals+payloads.
            guard selectedSlots.count <= 64 else {
                throw AppearanceError.sizeLimitExceeded(
                    limit: 64, actual: selectedSlots.count)
            }
            var prepared: [PreparedSlotWrite] = []
            var preparedBytes = 0
            prepared.reserveCapacity(selectedSlots.count)
            for slot in selectedSlots {
                let safeName = try Self.validateSlotNameStatic(slot.fileName)
                let fileURL = cacheDir.appendingPathComponent(safeName)
                guard let original = try AppearanceFileIO.readOptional(at: fileURL, maxBytes: 64 * 1024 * 1024), !original.isEmpty else {
                    throw AppearanceError.carPlayCacheNotFound
                }
                let pixelSize: CGSize
                if let parsedSize = CPBitmapTemplate.pixelSize(original) {
                    pixelSize = parsedSize
                } else if useSystem, let sysImage = SystemCPBitmapCodec.readImage(from: fileURL) {
                    pixelSize = CGSize(width: CGFloat(sysImage.width), height: CGFloat(sysImage.height))
                } else {
                    throw AppearanceError.cpBitmapRenderFailed
                }

                guard let fitted = Self.decodeAndFitImage(imageData, fitting: pixelSize) else {
                    throw AppearanceError.cpBitmapRenderFailed
                }

                let payload = try Self.encodeCPBitmap(
                    fitted,
                    original: original,
                    pixelSize: pixelSize,
                    order: order,
                    useSystemCodec: useSystem
                )
                guard CPBitmapTemplate.hasCPBitmapSignature(payload),
                      CPBitmapTemplate.pixelSize(payload) == pixelSize else {
                    throw AppearanceError.cpBitmapRenderFailed
                }
                preparedBytes += original.count + payload.count
                guard preparedBytes <= 256 * 1024 * 1024 else {
                    throw AppearanceError.sizeLimitExceeded(
                        limit: 256 * 1024 * 1024, actual: preparedBytes)
                }
                prepared.append(
                    PreparedSlotWrite(
                        fileName: safeName,
                        originalData: original,
                        payloadData: payload,
                        width: Int(pixelSize.width),
                        height: Int(pixelSize.height)
                    )
                )
            }
            return prepared
        }

        // Phase 2: Persist untouched first-time backups for every target slot before writing slot 0.
        for item in preparedWrites {
            try backUpOnce(original: item.originalData, fileName: item.fileName)
        }

        // Phase 3: Write each slot in deterministic order with Osmium Version/Journal & reread verification.
        // If ANY slot fails mid-batch, roll back every previously applied slot in reverse order.
        var appliedStates: [AppliedSlotState] = []
        let hook = beforeSlotWriteHook

        for (index, item) in preparedWrites.enumerated() {
            let taskID = UUID()
            let assetID = AppearanceAssetIDs.carPlaySlot(fileName: item.fileName)
            let beforeBlob = try await recorder.persistence.blobStore.store(data: item.originalData)
            let afterBlob = try await recorder.persistence.blobStore.store(data: item.payloadData)

            let backupVersion = try await recorder.recordVersion(
                assetID: assetID,
                primaryRelativePath: item.fileName,
                direction: .preWriteBackup,
                taskID: taskID,
                entries: [
                    VersionEntry(
                        relativePath: item.fileName,
                        existed: true,
                        blobDigest: beforeBlob.digest,
                        bytes: beforeBlob.bytes
                    )
                ],
                note: "Backup CarPlay slot \(item.fileName)",
                pinIfFirst: true
            )

            var journal = try await recorder.createPreparedJournal(
                taskID: taskID,
                assetID: assetID,
                relativePath: item.fileName,
                beforeExisted: true,
                beforeDigest: beforeBlob.digest,
                beforeBytes: beforeBlob.bytes,
                afterExisted: true,
                afterDigest: afterBlob.digest,
                afterBytes: afterBlob.bytes,
                backupVersionID: backupVersion.id
            )

            do {
                try Task.checkCancellation()
                try await recorder.transition(&journal, to: .writing)

                try await authorizer.withAuthorizedRoot(for: .carPlayWallpaperCache) { cacheDir in
                    try hook?(item.fileName, index)
                    let targetURL = cacheDir.appendingPathComponent(item.fileName)
                    try AppearanceFileIO.writeInPlaceVerified(item.payloadData, to: targetURL)
                }

                try await recorder.transition(&journal, to: .verifying)

                // Independent reread verification: SHA-256 + CPBitmap signature + pixel dimensions.
                let verifiedHash = try await authorizer.withAuthorizedRoot(for: .carPlayWallpaperCache) { cacheDir -> String in
                    let targetURL = cacheDir.appendingPathComponent(item.fileName)
                    guard let reread = try AppearanceFileIO.readOptional(at: targetURL, maxBytes: 64 * 1024 * 1024) else {
                        throw AppearanceError.cpBitmapVerificationFailed(item.fileName)
                    }
                    let actualHash = AppearanceFileIO.sha256Hex(reread)
                    let expectedSize = CGSize(width: CGFloat(item.width), height: CGFloat(item.height))
                    guard actualHash == afterBlob.digest,
                          CPBitmapTemplate.hasCPBitmapSignature(reread),
                          CPBitmapTemplate.pixelSize(reread) == expectedSize else {
                        throw AppearanceError.cpBitmapVerificationFailed(item.fileName)
                    }
                    return actualHash
                }

                let committedVersion = try await recorder.recordVersion(
                    assetID: assetID,
                    primaryRelativePath: item.fileName,
                    direction: .postWriteCommit,
                    taskID: taskID,
                    parentVersionID: backupVersion.id,
                    entries: [
                        VersionEntry(
                            relativePath: item.fileName,
                            existed: true,
                            blobDigest: afterBlob.digest,
                            bytes: afterBlob.bytes
                        )
                    ],
                    note: "Applied CarPlay wallpaper to \(item.fileName) (\(item.width)x\(item.height))"
                )
                try await recorder.transition(&journal, to: .completed)

                let outcome = CarPlaySlotApplyOutcome(
                    fileName: item.fileName,
                    verifiedSHA256: verifiedHash,
                    bytes: item.payloadData.count,
                    width: item.width,
                    height: item.height,
                    transactionID: journal.id,
                    backupVersionID: backupVersion.id,
                    committedVersionID: committedVersion.id
                )
                appliedStates.append(AppliedSlotState(prepared: item, outcome: outcome, journal: journal))
            } catch {
                // Fail current slot's journal (restoring current slot if it was partially mutated).
                try? await recorder.transition(&journal, to: .rollingBack, errorMessage: error.localizedDescription)
                var currentRollbackError: String?
                do {
                    try await rollbackSingleSlot(
                        fileName: item.fileName,
                        originalData: item.originalData,
                        expectedWrittenData: item.payloadData,
                        allowRestoreIfUnchanged: true
                    )
                    try? await recorder.transition(&journal, to: .failed, errorMessage: error.localizedDescription)
                } catch let rbErr {
                    currentRollbackError = rbErr.localizedDescription
                    try? await recorder.transition(
                        &journal,
                        to: .failed,
                        needsManualResolution: true,
                        recoveryDiagnosis: .externalModification,
                        errorMessage: rbErr.localizedDescription
                    )
                }

                // Roll back ALL previously committed slots in reverse order!
                var firstRollbackFailure: (slot: String, detail: String)? = currentRollbackError.map {
                    (item.fileName, $0)
                }
                for var prior in appliedStates.reversed() {
                    try? await recorder.transition(
                        &prior.journal,
                        to: .rollingBack,
                        errorMessage: "Batch interrupted at \(item.fileName): \(error.localizedDescription)"
                    )
                    do {
                        try await rollbackSingleSlot(
                            fileName: prior.prepared.fileName,
                            originalData: prior.prepared.originalData,
                            expectedWrittenData: prior.prepared.payloadData,
                            allowRestoreIfUnchanged: false
                        )
                        try? await recorder.transition(
                            &prior.journal,
                            to: .failed,
                            errorMessage: "Rolled back after batch interruption at \(item.fileName)."
                        )
                    } catch let rbErr {
                        if firstRollbackFailure == nil {
                            firstRollbackFailure = (prior.prepared.fileName, rbErr.localizedDescription)
                        }
                        try? await recorder.transition(
                            &prior.journal,
                            to: .failed,
                            needsManualResolution: true,
                            recoveryDiagnosis: .externalModification,
                            errorMessage: "Rollback blocked: \(rbErr.localizedDescription)"
                        )
                    }
                }

                if let failure = firstRollbackFailure {
                    throw AppearanceError.slotRollbackFailed(
                        slot: failure.slot,
                        originalError: error.localizedDescription,
                        rollbackError: failure.detail
                    )
                }
                throw error
            }
        }

        return CarPlayBatchApplyReceipt(appliedSlots: appliedStates.map(\.outcome))
    }

    // MARK: - Restore Single / All (Leaves Neighbor Slots Untouched)

    public func restore(slotFileName: String) async throws {
        let safeName = try validatedSlotFileName(slotFileName)
        let backupURL = backupDirectory.appendingPathComponent(safeName)
        guard let backupData = try AppearanceFileIO.readOptional(at: backupURL, maxBytes: 64 * 1024 * 1024),
              !backupData.isEmpty,
              CPBitmapTemplate.hasCPBitmapSignature(backupData),
              CPBitmapTemplate.pixelSize(backupData) != nil else {
            throw AppearanceError.carPlayBackupMissing(safeName)
        }

        let currentData = try await authorizer.withAuthorizedRoot(for: .carPlayWallpaperCache) { cacheDir -> Data in
            let url = cacheDir.appendingPathComponent(safeName)
            guard let data = try AppearanceFileIO.readOptional(at: url, maxBytes: 64 * 1024 * 1024), !data.isEmpty else {
                throw AppearanceError.carPlayCacheNotFound
            }
            return data
        }

        let taskID = UUID()
        let assetID = AppearanceAssetIDs.carPlaySlot(fileName: safeName)
        let beforeBlob = try await recorder.persistence.blobStore.store(data: currentData)
        let targetBlob = try await recorder.persistence.blobStore.store(data: backupData)

        let preRestoreVersion = try await recorder.recordVersion(
            assetID: assetID,
            primaryRelativePath: safeName,
            direction: .preRestoreBackup,
            taskID: taskID,
            entries: [
                VersionEntry(
                    relativePath: safeName,
                    existed: true,
                    blobDigest: beforeBlob.digest,
                    bytes: beforeBlob.bytes
                )
            ],
            note: "Pre-restore backup for CarPlay slot \(safeName)"
        )

        var journal = try await recorder.createPreparedJournal(
            taskID: taskID,
            assetID: assetID,
            relativePath: safeName,
            beforeExisted: true,
            beforeDigest: beforeBlob.digest,
            beforeBytes: beforeBlob.bytes,
            afterExisted: true,
            afterDigest: targetBlob.digest,
            afterBytes: targetBlob.bytes,
            backupVersionID: preRestoreVersion.id
        )

        do {
            try await recorder.transition(&journal, to: .writing)
            try await authorizer.withAuthorizedRoot(for: .carPlayWallpaperCache) { cacheDir in
                let targetURL = cacheDir.appendingPathComponent(safeName)
                try AppearanceFileIO.writeInPlaceVerified(backupData, to: targetURL)
            }
            try await recorder.transition(&journal, to: .verifying)
            try AppearanceFileIO.removeIfPresent(at: backupURL)

            _ = try await recorder.recordVersion(
                assetID: assetID,
                primaryRelativePath: safeName,
                direction: .restoreCommit,
                taskID: taskID,
                parentVersionID: preRestoreVersion.id,
                entries: [
                    VersionEntry(
                        relativePath: safeName,
                        existed: true,
                        blobDigest: targetBlob.digest,
                        bytes: targetBlob.bytes
                    )
                ],
                note: "Restored original CarPlay slot \(safeName)"
            )
            try await recorder.transition(&journal, to: .completed)
        } catch {
            try? await recorder.transition(&journal, to: .failed, errorMessage: error.localizedDescription)
            throw error
        }
    }

    public func restoreAll() async throws -> Int {
        let fm = FileManager()
        guard fm.fileExists(atPath: backupDirectory.path) else {
            return 0
        }
        let backupFiles = try fm.contentsOfDirectory(atPath: backupDirectory.path)
            .filter { $0.hasSuffix(".cpbitmap") }
            .sorted()

        var restoredCount = 0
        for name in backupFiles {
            let safeName = try validatedSlotFileName(name)
            let existsInCache = try await authorizer.withAuthorizedRoot(for: .carPlayWallpaperCache) { cacheDir in
                FileManager().fileExists(atPath: cacheDir.appendingPathComponent(safeName).path)
            }
            guard existsInCache else { continue }
            try await restore(slotFileName: safeName)
            restoredCount += 1
        }
        return restoredCount
    }

    // MARK: - Internal Helpers

    private func rollbackSingleSlot(
        fileName: String,
        originalData: Data,
        expectedWrittenData: Data,
        allowRestoreIfUnchanged: Bool
    ) async throws {
        try await authorizer.withAuthorizedRoot(for: .carPlayWallpaperCache) { cacheDir in
            let url = cacheDir.appendingPathComponent(fileName)
            guard let actual = try AppearanceFileIO.readOptional(at: url, maxBytes: 64 * 1024 * 1024) else {
                throw AppearanceError.externalModificationDetected(fileName)
            }
            if actual == originalData {
                return
            }
            if actual == expectedWrittenData || allowRestoreIfUnchanged {
                try AppearanceFileIO.writeInPlaceVerified(originalData, to: url)
                return
            }
            // Ownership protection: disk holds neither original nor our written payload -> external edit!
            throw AppearanceError.externalModificationDetected(fileName)
        }
    }

    private func resolveSlots(_ slots: [CarPlaySlot], scope: CarPlaySlotScope) throws -> [CarPlaySlot] {
        switch scope {
        case .single(let fileName):
            let safe = try validatedSlotFileName(fileName)
            return slots.filter { $0.fileName == safe }
        case .darkOnly:
            return slots.filter { $0.appearance == .dark }
        case .lightOnly:
            return slots.filter { $0.appearance == .light }
        case .all:
            return slots
        case .selected(let names):
            let safeSet = Set(try names.map { try validatedSlotFileName($0) })
            return slots.filter { safeSet.contains($0.fileName) }
        }
    }

    private func validatedSlotFileName(_ fileName: String) throws -> String {
        try Self.validateSlotNameStatic(fileName)
    }

    private static func validateSlotNameStatic(_ fileName: String) throws -> String {
        guard !fileName.isEmpty,
              !fileName.contains("/"),
              !fileName.contains("\\"),
              !fileName.contains(".."),
              let regex = try? NSRegularExpression(pattern: Self.filePattern),
              regex.firstMatch(in: fileName, range: NSRange(fileName.startIndex..., in: fileName)) != nil else {
            throw AppearanceError.unsafePath(fileName)
        }
        return fileName
    }

    private func backUpOnce(original: Data, fileName: String) throws {
        let dest = backupDirectory.appendingPathComponent(fileName)
        let fm = FileManager()
        if fm.fileExists(atPath: dest.path) {
            return
        }
        try AppearanceFileIO.writeAtomicVerified(original, to: dest)
    }

    private static func encodeCPBitmap(
        _ image: CGImage,
        original: Data,
        pixelSize: CGSize,
        order: CarPlayChannelOrder,
        useSystemCodec: Bool
    ) throws -> Data {
        // The system codec always writes its own (BGRA) channel order and
        // silently ignores `order`. A non-default order must therefore go
        // through the manual template render — the same path preview uses —
        // so what the user previewed is exactly what gets applied.
        if useSystemCodec && order == .bgra && SystemCPBitmapCodec.isAvailable() {
            let tmp = FileManager().temporaryDirectory.appendingPathComponent("osmium-cp-\(UUID().uuidString).cpbitmap")
            defer { try? FileManager().removeItem(at: tmp) }
            if SystemCPBitmapCodec.write(image: image, to: tmp),
               let data = try? Data(contentsOf: tmp),
               CPBitmapTemplate.hasCPBitmapSignature(data),
               CPBitmapTemplate.pixelSize(data) == pixelSize {
                return data
            }
        }
        let template = try CPBitmapTemplate.parse(original)
        guard pixelSize == CGSize(width: CGFloat(template.width), height: CGFloat(template.height)) else {
            throw AppearanceError.cpBitmapRenderFailed
        }
        return try template.render(image: image, order: order)
    }

    private static func decodeAndFitImage(_ data: Data, fitting size: CGSize) -> CGImage? {
        guard size.width >= 1,
              size.height >= 1,
              size.width <= CGFloat(CPBitmapTemplate.maxDimension),
              size.height <= CGFloat(CPBitmapTemplate.maxDimension),
              size.width * size.height <= CGFloat(CPBitmapTemplate.maxPixelBytes / 4),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let photo = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: min(max(Int(size.width), Int(size.height)) * 2, CPBitmapTemplate.maxDimension)
              ] as CFDictionary) else {
            return nil
        }
        let width = Int(size.width)
        let height = Int(size.height)
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        let rect = CPBitmapTemplate.aspectFillRect(
            imageSize: CGSize(width: CGFloat(photo.width), height: CGFloat(photo.height)),
            targetSize: size,
            center: CGPoint(x: 0.5, y: 0.5)
        )
        ctx.draw(photo, in: rect)
        return ctx.makeImage()
    }
}
