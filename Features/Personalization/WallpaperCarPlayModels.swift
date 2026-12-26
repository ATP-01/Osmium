// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import ImageIO
import Observation

// MARK: - Wallpaper Packages

@MainActor
@Observable
final class WallpaperPackageModel {
    let services: AppearanceServices?

    private(set) var packs: [WallpaperPack] = []
    private(set) var previews: [UUID: Data] = [:]
    private(set) var restorable = false
    private(set) var busy = false
    private(set) var loaded = false
    private(set) var failure: String? {
        didSet { if failure != nil { failureToken &+= 1 } }
    }
    private(set) var failureToken = 0
    private(set) var message: String?

    /// Import is a local library operation; the device container is only touched by `apply`.
    private(set) var importing = false

    init(services: AppearanceServices?) {
        self.services = services
    }

    var authorized: Bool { services != nil }

    func load() async {
        guard !busy else { return }
        guard services != nil else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        await reloadAfterWrite()
    }

    func importArchive(at url: URL) async {
        guard !busy, !importing else { return }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        importing = true
        busy = true
        defer {
            busy = false
            importing = false
        }
        failure = nil
        message = nil
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        do {
            let before = Set(packs.map(\.id))
            let list = try await services.wallpapers.importWallpaperArchive(at: url, id: UUID())
            let added = list.filter { !before.contains($0.id) }
            pendingMessage = appearanceString("wallpapers.pack.imported", added.count)
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            pendingFailure = appearanceErrorText(error)
        }
        await reloadAfterWrite(suppressFailure: wasCancelled || pendingFailure != nil)
        if let pendingFailure {
            failure = pendingFailure
            message = nil
        } else if !wasCancelled {
            message = pendingMessage
        }
    }

    func apply(_ pack: WallpaperPack) async {
        guard !busy else { return }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        do {
            let receipt = try await services.wallpapers.applyWallpaper(id: pack.id)
            for relative in receipt.installedRelatives {
                guard try await services.installedWallpaperExists(relative: relative) else {
                    throw AppearanceVerifyFailure.installedFileMissing(relative)
                }
            }
            // Provider determination is unverified (first existing
            // store): files are verified on disk, but if PosterBoard's
            // active provider is the other store the wallpaper will
            // not appear — disclose instead of plain success.
            pendingMessage = appearanceString(
                "wallpapers.pack.applied",
                receipt.pack.name,
                receipt.installedRelatives.count
            ) + " " + appearanceString("wallpapers.pack.provider_hint")
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            pendingFailure = appearanceErrorText(error)
        }
        await reloadAfterWrite(suppressFailure: wasCancelled || pendingFailure != nil)
        if let pendingFailure {
            failure = pendingFailure
            message = nil
        } else if !wasCancelled {
            message = pendingMessage
        }
    }

    /// Deletes only the local imported copy; installed descriptors stay on the device.
    func deleteLocal(_ pack: WallpaperPack) async {
        guard !busy else { return }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        do {
            try await services.wallpapers.deleteImportedWallpaper(id: pack.id)
            pendingMessage = appearanceString("wallpapers.pack.deleted_local", pack.name)
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            pendingFailure = appearanceErrorText(error)
        }
        await reloadAfterWrite(suppressFailure: wasCancelled || pendingFailure != nil)
        if pendingFailure == nil, !wasCancelled { previews[pack.id] = nil }
        if let pendingFailure {
            failure = pendingFailure
            message = nil
        } else if !wasCancelled {
            message = pendingMessage
        }
    }

    /// Uninstalls this pack's descriptors from the device container.
    func uninstall(_ pack: WallpaperPack) async {
        guard !busy else { return }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        do {
            _ = try await services.wallpapers.removeWallpaper(id: pack.id)
            pendingMessage = appearanceString("wallpapers.pack.uninstalled", pack.name)
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            pendingFailure = appearanceErrorText(error)
        }
        // The local package (and its preview) survives uninstall; only the
        // installed descriptors were removed.
        await reloadAfterWrite(suppressFailure: wasCancelled || pendingFailure != nil)
        if let pendingFailure {
            failure = pendingFailure
            message = nil
        } else if !wasCancelled {
            message = pendingMessage
        }
    }

    func restoreOriginal() async {
        guard !busy else { return }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        do {
            _ = try await services.wallpapers.restoreOriginalWallpapers()
            pendingMessage = appearanceString("wallpapers.restored_original")
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            pendingFailure = appearanceErrorText(error)
        }
        await reloadAfterWrite(suppressFailure: wasCancelled || pendingFailure != nil)
        if let pendingFailure {
            failure = pendingFailure
            message = nil
        } else if !wasCancelled {
            message = pendingMessage
        }
    }

    /// Re-reads the local wallpaper library. A reload failure never hides the outcome of the
    /// device write that preceded it.
    private func reloadAfterWrite(suppressFailure: Bool = false) async {
        guard let services else { return }
        do {
            let list = try await services.wallpapers.listWallpapers()
            packs = list
            restorable = try await services.wallpapers.hasRestorableWallpapers()
            var loadedPreviews: [UUID: Data] = [:]
            for pack in list {
                if let data = try? await services.wallpapers.wallpaperPreview(id: pack.id) {
                    loadedPreviews[pack.id] = data
                }
            }
            previews = loadedPreviews
            loaded = true
        } catch {
            if !suppressFailure, failure == nil, !(error is CancellationError) {
                failure = appearanceErrorText(error)
            }
        }
    }
}

// MARK: - Video Wallpapers

struct WallpaperVideoDraftItem: Identifiable, Equatable {
    var url: URL
    var duration: Double
    var id: URL { url }
}

struct WallpaperVideoDraft: Equatable {
    var clips: [WallpaperVideoDraftItem] = []
    var autoReverses = false
    var ignoreTwelveSecondLimit = false
    var name = ""
}

@MainActor
@Observable
final class WallpaperVideoModel {
    private let services: AppearanceServices?

    private(set) var busy = false
    private(set) var loaded = false
    private(set) var failure: String? {
        didSet { if failure != nil { failureToken &+= 1 } }
    }
    private(set) var failureToken = 0
    private(set) var message: String?
    private(set) var progress: (done: Int, total: Int)?
    /// Pack generated by the last successful generation, not yet applied.
    private(set) var generatedPackID: UUID?

    var draft = WallpaperVideoDraft() {
        didSet {
            if draft != oldValue { generatedPackID = nil }
        }
    }

    init(services: AppearanceServices?) {
        self.services = services
    }

    var authorized: Bool { services != nil }
    var dirty: Bool { !draft.clips.isEmpty }

    /// Deletes a copied clip file, but only inside the imports folder this
    /// model owns — never a user original that happens to be referenced.
    private func deleteImportedClipFile(_ url: URL) {
        guard let services else { return }
        let imports = services.storageDirectory
            .appendingPathComponent("VideoImports", isDirectory: true)
            .standardizedFileURL
        let target = url.standardizedFileURL
        guard target.path.hasPrefix(imports.path + "/") else { return }
        try? FileManager().removeItem(at: target)
    }

    private func deleteImportedClipFiles(_ urls: [URL]) {
        // Never delete a copy the current draft still references (a failed
        // batch may contain a duplicate of an already-added clip).
        let referenced = Set(draft.clips.map(\.url))
        for url in urls where !referenced.contains(url) { deleteImportedClipFile(url) }
    }

    var canGenerate: Bool { authorized && dirty && !busy }

    var bounds: WallpaperVideoBounds {
        WallpaperVideoBounds(ignoreTwelveSecondLimit: draft.ignoreTwelveSecondLimit)
    }

    func load() async {
        guard !busy else { return }
        guard services != nil else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        loaded = true
    }

    func addClips(_ urls: [URL]) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        var pendingFailure: String?
        for (index, url) in urls.enumerated() {
            if draft.clips.contains(where: { $0.url == url }) { continue }
            guard draft.clips.count < WallpaperVideoBounds.maxVideosPerBatch else {
                pendingFailure = appearanceString(
                    "appearance.error.video_count",
                    draft.clips.count + 1,
                    WallpaperVideoBounds.maxVideosPerBatch
                )
                // Copies that never enter the draft must not leak.
                deleteImportedClipFiles(Array(urls[index...]))
                break
            }
            do {
                let duration = try await WallpaperVideoEngine.duration(of: url)
                try bounds.validateDuration(duration)
                draft.clips.append(WallpaperVideoDraftItem(url: url, duration: duration))
            } catch {
                if !(error is CancellationError) {
                    pendingFailure = appearanceErrorText(error)
                }
                deleteImportedClipFiles(Array(urls[index...]))
                break
            }
        }
        if let pendingFailure { failure = pendingFailure }
    }

    func removeClip(_ item: WallpaperVideoDraftItem) {
        guard !busy else { return }
        draft.clips.removeAll { $0.url == item.url }
        deleteImportedClipFile(item.url)
    }

    func discard() {
        guard !busy else { return }
        let clipURLs = draft.clips.map(\.url)
        draft = WallpaperVideoDraft()
        deleteImportedClipFiles(clipURLs)
        failure = nil
        message = nil
        progress = nil
        generatedPackID = nil
    }

    /// Generates real descriptors locally and imports them into the wallpaper library.
    /// Nothing is written to the PosterBoard container here. Returns the new pack id, or
    /// `nil` when generation failed — the draft is kept for a retry.
    private func generateLocked() async -> UUID? {
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return nil
        }
        if let generatedPackID {
            message = appearanceString("wallpapers.video.generated", draft.clips.count)
            return generatedPackID
        }
        let specs = draft.clips.map {
            WallpaperVideoSpec(url: $0.url, duration: $0.duration, autoReverses: draft.autoReverses)
        }
        do {
            try WallpaperVideoEngine.validateBatch(specs, bounds: bounds)
        } catch {
            if !(error is CancellationError) {
                failure = appearanceErrorText(error)
            }
            return nil
        }

        failure = nil
        message = nil
        generatedPackID = nil

        let staging = services.storageDirectory
            .appendingPathComponent("GeneratedDescriptors", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager().createDirectory(at: staging, withIntermediateDirectories: true)
            for spec in specs {
                let total = max(1, Int((spec.duration * WallpaperVideoBounds.maxFrameRate).rounded(.towardZero)))
                progress = (0, total)
                _ = try await WallpaperVideoEngine.makeVideoDescriptor(
                    from: spec.url,
                    autoReverses: spec.autoReverses,
                    bounds: bounds,
                    in: staging,
                    progress: { [weak self] done, expected in
                        Task { @MainActor in
                            self?.progress = (done, max(expected, done))
                        }
                    }
                )
            }
            let trimmed = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let packName = trimmed.isEmpty
                ? appearanceString("wallpapers.video.default_name")
                : trimmed
            let packID = UUID()
            let list = try await services.wallpapers.importGeneratedDescriptorDirectory(
                at: staging,
                name: packName,
                id: packID
            )
            guard list.contains(where: { $0.id == packID }) else {
                failure = appearanceString("appearance.error.pack_not_found", packID.uuidString)
                return nil
            }
            generatedPackID = packID
            message = appearanceString("wallpapers.video.generated", specs.count)
            return packID
        } catch {
            if !(error is CancellationError) {
                failure = appearanceErrorText(error)
            }
            return nil
        }
    }

    /// Generates and imports only; the device container stays untouched.
    func generate() async {
        guard canGenerate else {
            if !authorized { failure = appearanceString("appearance.authorization.required") }
            return
        }
        busy = true
        defer {
            busy = false
            progress = nil
        }
        _ = await generateLocked()
        try? cleanupStaging()
    }

    /// Generates and applies in one confirmed action. Nothing is reported as success unless
    /// the engine commits and every installed descriptor is independently re-checked.
    func generateAndApply() async {
        guard canGenerate else {
            if !authorized { failure = appearanceString("appearance.authorization.required") }
            return
        }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer {
            busy = false
            progress = nil
        }
        guard let packID = await generateLocked() else {
            try? cleanupStaging()
            return
        }
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        do {
            let receipt = try await services.wallpapers.applyWallpaper(id: packID)
            for relative in receipt.installedRelatives {
                guard try await services.installedWallpaperExists(relative: relative) else {
                    throw AppearanceVerifyFailure.installedFileMissing(relative)
                }
            }
            pendingMessage = appearanceString(
                "wallpapers.video.applied",
                receipt.pack.name,
                receipt.installedRelatives.count
            )
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            pendingFailure = appearanceErrorText(error)
        }
        try? cleanupStaging()
        if let pendingFailure {
            // The clip draft is kept so the user can retry or discard it.
            failure = pendingFailure
            message = nil
        } else if !wasCancelled {
            let clipURLs = draft.clips.map(\.url)
            draft = WallpaperVideoDraft()
            generatedPackID = nil
            deleteImportedClipFiles(clipURLs)
            message = pendingMessage
        }
    }

    private func cleanupStaging() throws {
        guard let services else { return }
        let root = services.storageDirectory.appendingPathComponent("GeneratedDescriptors", isDirectory: true)
        let fm = FileManager()
        guard fm.fileExists(atPath: root.path) else { return }
        for url in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            try? fm.removeItem(at: url)
        }
    }
}

// MARK: - CarPlay Slots

enum CarPlayScopeSelection: String, CaseIterable, Identifiable, Sendable {
    case all
    case darkOnly
    case lightOnly
    case single

    var id: String { rawValue }

    var titleKey: String { "wallpapers.carplay.scope_mode.\(rawValue)" }

    var engineScope: CarPlaySlotScope? {
        switch self {
        case .all: return .all
        case .darkOnly: return .darkOnly
        case .lightOnly: return .lightOnly
        case .single: return nil
        }
    }
}

struct CarPlayDraft: Equatable {
    var imageData: Data?
    var imageName: String = ""
    var order: CarPlayChannelOrder = .bgra
    var scope: CarPlayScopeSelection = .all
    var singleSlotFileName: String = ""
}

@MainActor
@Observable
final class CarPlayModel {
    private let services: AppearanceServices?
    private var pendingVerification: CarPlayBatchApplyReceipt?

    private(set) var slots: [CarPlaySlot] = []
    private(set) var previews: [String: Data] = [:]
    private(set) var busy = false
    private(set) var loaded = false
    private(set) var failure: String? {
        didSet { if failure != nil { failureToken &+= 1 } }
    }
    /// Re-alert token: same-text repeat failure must popup again.
    private(set) var failureToken = 0
    private(set) var message: String?
    private(set) var lastApplied: [CarPlaySlotApplyOutcome] = []

    var draft = CarPlayDraft() {
        didSet {
            if draft != oldValue { pendingVerification = nil }
        }
    }

    init(services: AppearanceServices?) {
        self.services = services
    }

    var authorized: Bool { services != nil }
    var dirty: Bool { draft.imageData != nil }
    /// No target slots (never-used CarPlay, or a dark/light scope
    /// with no matching slot) means Apply could only fail; keep it
    /// unlit so the blocked hint explains instead of a popup.
    var canApply: Bool {
        authorized && loaded && dirty && !busy && resolvedScope != nil && !targetSlots.isEmpty
    }

    var targetSlots: [CarPlaySlot] {
        switch draft.scope {
        case .all:
            return slots
        case .darkOnly:
            return slots.filter { $0.appearance == .dark }
        case .lightOnly:
            return slots.filter { $0.appearance == .light }
        case .single:
            return slots.filter { $0.fileName == draft.singleSlotFileName }
        }
    }

    private var resolvedScope: CarPlaySlotScope? {
        switch draft.scope {
        case .single:
            return draft.singleSlotFileName.isEmpty ? nil : .single(draft.singleSlotFileName)
        case .all, .darkOnly, .lightOnly:
            return draft.scope.engineScope
        }
    }

    func load() async {
        guard !busy else { return }
        guard services != nil else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        await reloadAfterWrite()
    }

    func rescan() async {
        guard !busy else { return }
        guard services != nil else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        await reloadAfterWrite()
        if failure == nil, !Task.isCancelled {
            message = appearanceString("wallpapers.carplay.scanned", slots.count)
        }
    }

    func setImage(_ data: Data, name: String) {
        guard !busy else { return }
        // Reject undecodable bytes now, not as a fake-staged draft
        // that only fails at preview/apply. Header existence is
        // not enough: truncated data with a readable header must
        // fail here (status + dimension caps + decode probe).
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                  as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0,
              width <= 16_384, height <= 16_384,
              width * height <= 64 * 1024 * 1024,
              CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 64,
                  kCGImageSourceShouldCacheImmediately: true,
              ] as [CFString: Any] as CFDictionary) != nil
        else {
            failure = appearanceString("wallpapers.carplay.invalid_image")
            return
        }
        draft.imageData = data
        draft.imageName = name
        previews = [:]
        failure = nil
        message = nil
    }

    /// Renders a per-slot PNG preview without touching disk, versions, or journals.
    func preview(slotFileName: String) async {
        guard !busy else { return }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        guard let imageData = draft.imageData else {
            failure = appearanceString("wallpapers.carplay.need_image")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        do {
            previews[slotFileName] = try await services.carPlay.renderPreviewPNG(
                imageData: imageData,
                for: slotFileName,
                order: draft.order
            )
        } catch {
            if !(error is CancellationError) {
                failure = appearanceErrorText(error)
            }
        }
    }

    func previewAllTargets() async {
        guard !busy else { return }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        guard let imageData = draft.imageData else {
            failure = appearanceString("wallpapers.carplay.need_image")
            return
        }
        let targets = targetSlots
        guard !targets.isEmpty else {
            failure = appearanceString("appearance.error.carplay_cache")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        do {
            var rendered: [String: Data] = [:]
            for slot in targets {
                rendered[slot.fileName] = try await services.carPlay.renderPreviewPNG(
                    imageData: imageData,
                    for: slot.fileName,
                    order: draft.order
                )
            }
            previews = rendered
        } catch {
            if !(error is CancellationError) {
                failure = appearanceErrorText(error)
            }
        }
    }

    func discard() {
        guard !busy else { return }
        draft = CarPlayDraft()
        previews = [:]
        failure = nil
        message = nil
    }

    func apply() async {
        guard canApply else {
            if !authorized { failure = appearanceString("appearance.authorization.required") }
            else if draft.imageData == nil { failure = appearanceString("wallpapers.carplay.need_image") }
            else if resolvedScope == nil { failure = appearanceString("wallpapers.carplay.need_slot") }
            return
        }
        guard let services, let imageData = draft.imageData, let scope = resolvedScope else { return }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        do {
            let receipt: CarPlayBatchApplyReceipt
            if let pendingVerification {
                receipt = pendingVerification
            } else {
                let committed = try await services.carPlay.apply(
                    imageData: imageData,
                    to: scope,
                    order: draft.order
                )
                pendingVerification = committed
                receipt = committed
            }
            // Independent reread of every written slot.
            for outcome in receipt.appliedSlots {
                let digest = try await services.rereadCarPlaySlotDigest(fileName: outcome.fileName)
                guard digest == outcome.verifiedSHA256 else {
                    throw AppearanceVerifyFailure.slotDigestMismatch(outcome.fileName)
                }
            }
            lastApplied = receipt.appliedSlots
            pendingMessage = appearanceString("wallpapers.carplay.applied", receipt.appliedSlots.count)
        } catch AppearanceVerifyFailure.slotDigestMismatch(let fileName) {
            pendingVerification = nil
            pendingFailure = appearanceErrorText(AppearanceVerifyFailure.slotDigestMismatch(fileName))
        } catch AppearanceError.carPlayCacheNotFound {
            pendingVerification = nil
            pendingFailure = appearanceErrorText(AppearanceError.carPlayCacheNotFound)
        } catch AppearanceError.unrecognizedCPBitmap(let code) {
            pendingVerification = nil
            pendingFailure = appearanceErrorText(AppearanceError.unrecognizedCPBitmap(code))
        } catch is CancellationError {
            // A committed batch is only reread after a transient verification failure.
            wasCancelled = true
        } catch {
            // A committed batch is only reread after a transient verification failure.
            pendingFailure = appearanceErrorText(error)
        }
        await reloadAfterWrite(suppressFailure: wasCancelled || pendingFailure != nil)
        if let pendingFailure {
            failure = pendingFailure
            message = nil
        } else if !wasCancelled {
            message = pendingMessage
            pendingVerification = nil
            draft.imageData = nil
            draft.imageName = ""
            previews = [:]
        }
    }

    func restoreSlot(_ fileName: String) async {
        guard !busy else { return }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        do {
            try await services.carPlay.restore(slotFileName: fileName)
            let refreshed = try await services.carPlay.listSlots()
            guard refreshed.first(where: { $0.fileName == fileName })?.hasBackup == false else {
                throw AppearanceVerifyFailure.slotBackupStillPresent(fileName)
            }
            pendingMessage = appearanceString("wallpapers.carplay.restored_slot", fileName)
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            pendingFailure = appearanceErrorText(error)
        }
        await reloadAfterWrite(suppressFailure: wasCancelled || pendingFailure != nil)
        if let pendingFailure {
            failure = pendingFailure
            message = nil
        } else if !wasCancelled {
            message = pendingMessage
        }
    }

    func restoreAll() async {
        guard !busy else { return }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        do {
            let count = try await services.carPlay.restoreAll()
            pendingMessage = appearanceString("wallpapers.carplay.restored_all", count)
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            pendingFailure = appearanceErrorText(error)
        }
        await reloadAfterWrite(suppressFailure: wasCancelled || pendingFailure != nil)
        if let pendingFailure {
            failure = pendingFailure
            message = nil
        } else if !wasCancelled {
            message = pendingMessage
        }
    }

    /// Re-reads the CarPlay slot list after a device write. A reload failure never hides the
    /// outcome of the write itself.
    private func reloadAfterWrite(suppressFailure: Bool = false) async {
        guard let services else { return }
        do {
            slots = try await services.carPlay.listSlots()
            loaded = true
        } catch {
            if !suppressFailure, failure == nil, !(error is CancellationError) {
                failure = appearanceErrorText(error)
            }
        }
    }
}
