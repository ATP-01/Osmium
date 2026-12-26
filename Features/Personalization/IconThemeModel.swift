// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

/// One staged icon replacement. Nothing here touches the device until `apply()` runs.
struct IconThemeDraftItem: Identifiable, Equatable, Sendable {
    var bundleID: String
    var title: String
    var iconPNG: Data

    var id: String { bundleID }
}

struct IconThemeDraft: Equatable {
    var items: [IconThemeDraftItem] = []
    var hideOriginal: Bool = true
}

@MainActor
@Observable
final class IconThemeModel {
    private let services: AppearanceServices?

    private(set) var apps: [HomeScreenApp] = []
    private(set) var records: [ThemedIconRecord] = []
    private(set) var thumbnails: [UUID: Data] = [:]
    private(set) var hasOriginalBackup = false
    private(set) var busy = false
    private(set) var loaded = false
    private(set) var failure: String? {
        didSet { if failure != nil { failureToken &+= 1 } }
    }
    /// Bumps on every failure assignment, including a synchronous
    /// same-text re-failure (stage validation) where SwiftUI
    /// onChange(of: failure) sees no net change and would not
    /// re-alert. The view mirrors on token change.
    private(set) var failureToken = 0
    private(set) var message: String?

    var draft = IconThemeDraft()

    /// Image read from the file importer but not yet staged. Stays local until `stage(...)`.
    private(set) var pendingImage: Data?
    private(set) var pendingImageName = ""
    /// PNG file names from a batch import that could not be matched to a bundle ID.
    private(set) var unmatchedNames: [String] = []
    /// Reason the last import attempt failed. Never replaced by a generic message.
    private(set) var importFailure: String? {
        didSet { if importFailure != nil { importFailureToken &+= 1 } }
    }
    private(set) var importFailureToken = 0

    /// Partial batch result. Applied items stay committed and restorable; the failed item and
    /// its real reason are surfaced so the remaining draft can be retried or discarded.
    private(set) var partialFailure: String?
    @ObservationIgnored private var batchTask: Task<BatchOutcome, Never>?
    @ObservationIgnored private var batchCancelRequested = false
    /// Batch progress for the page chrome (stage 15).
    private(set) var batchDoneCount = 0
    private(set) var batchTotalCount = 0

    /// Leaving the page cancels an in-flight batch instead of
    /// orphaning a detached reader (stage 14). The partial result
    /// is reported as cancelled, never as a completed import.
    func cancelBatchImport() {
        batchCancelRequested = true
        batchTask?.cancel()
    }

    init(services: AppearanceServices?) {
        self.services = services
    }

    var authorized: Bool { services != nil }
    var dirty: Bool { !draft.items.isEmpty }
    var canApply: Bool { authorized && loaded && dirty && !busy && draftProblem == nil }

    func load() async {
        guard !busy else { return }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        partialFailure = nil
        importFailure = nil
        unmatchedNames = []
        do {
            let scanned = try await services.iconTheme.scanHomeScreenApps()
            let loadedRecords = try await services.iconTheme.loadRecords()
            apps = scanned
            records = loadedRecords
            hasOriginalBackup = await services.iconTheme.hasOriginalLayoutBackup()
            thumbnails = await services.iconTheme.thumbnailData(for: loadedRecords)
            loaded = true
            draft = IconThemeDraft()
            pendingImage = nil
            pendingImageName = ""
        } catch {
            if !(error is CancellationError) {
                failure = appearanceErrorText(error)
            }
        }
    }

    // MARK: Import

    /// Reads one picked image file into the page draft. Nothing is written to the device.
    /// Busy is claimed for the whole read+transcode: without it the
    /// page looked idle during a slow iCloud read and Discard/Apply/
    /// a second import raced the landing image (stage 15).
    func importSingleImage(_ result: Result<URL, Error>) async {
        guard !busy else {
            setImportFailure(appearanceString("home_icons.import.dropped_busy"))
            return
        }
        importFailure = nil
        busy = true
        defer { busy = false }
        do {
            let url = try result.get()
            // Read off-main: 24MB + transcode must not freeze UI.
            let (name, data) = try await Task.detached(priority: .userInitiated) {
                try appearanceReadPickedData(.success(url), limit: Self.maxIconBytes)
            }.value
            await landSingleImage(name: name, data: data)
        } catch {
            if !isUserCancelledError(error) {
                importFailure = appearanceErrorText(error)
                message = nil
            }
        }
    }

    /// Async landing path: transcode off-main with busy claimed.
    func importSingleImageDataAsync(name: String, data: Data) async {
        guard !busy else {
            setImportFailure(appearanceString("home_icons.import.dropped_busy"))
            return
        }
        busy = true
        defer { busy = false }
        await landSingleImage(name: name, data: data)
    }

    /// Landing with busy already held by the caller.
    private func landSingleImage(name: String, data: Data) async {
        guard !data.isEmpty else {
            importFailure = appearanceString("appearance.error.invalid_icon_image")
            message = nil
            return
        }
        guard data.count <= Self.maxIconBytes else {
            importFailure = appearanceErrorText(
                AppearanceError.sizeLimitExceeded(limit: Self.maxIconBytes, actual: data.count))
            message = nil
            return
        }
        let png = await Task.detached(priority: .userInitiated) {
            Self.normalizedIconPNG(data)
        }.value
        guard let png else {
            importFailure = appearanceString("appearance.error.invalid_icon_image")
            message = nil
            return
        }
        guard png.count <= Self.maxIconBytes else {
            importFailure = appearanceErrorText(
                AppearanceError.sizeLimitExceeded(limit: Self.maxIconBytes, actual: png.count))
            message = nil
            return
        }
        pendingImage = png
        pendingImageName = name
        importFailure = nil
    }

    /// Shared landing path for both import sources （文件 file importer
    /// and 相册 PhotosPicker): same size limit and failure surfacing,
    /// so the source choice cannot bypass validation.
    func importSingleImageData(name: String, data: Data) {
        guard !busy else {
            setImportFailure(appearanceString("home_icons.import.dropped_busy"))
            return
        }
        importFailure = nil
        guard !data.isEmpty else {
            importFailure = appearanceString("appearance.error.invalid_icon_image")
            return
        }
        guard data.count <= Self.maxIconBytes else {
            importFailure = appearanceErrorText(
                AppearanceError.sizeLimitExceeded(limit: Self.maxIconBytes, actual: data.count)
            )
            return
        }
        // The engine writes pending bytes verbatim as icon.png, so
        // non-PNG sources (the photo library's default HEIC/JPEG)
        // must be transcoded here or the home-screen icon may not
        // render despite a successful-looking apply.
        guard let png = Self.normalizedIconPNG(data) else {
            importFailure = appearanceString("appearance.error.invalid_icon_image")
            return
        }
        guard png.count <= Self.maxIconBytes else {
            importFailure = appearanceErrorText(
                AppearanceError.sizeLimitExceeded(limit: Self.maxIconBytes, actual: png.count)
            )
            return
        }
        pendingImage = png
        pendingImageName = name
        importFailure = nil
    }

    /// PNG bytes for the staged icon: an already-PNG image within
    /// sane dimensions passes through untouched; anything else is
    /// decoded with a bounded thumbnail (never full-size) and
    /// re-encoded as PNG. Nil when undecodable.
    nonisolated static func normalizedIconPNG(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0,
              // Dimension bomb guard: thumbnail decode is not
              // guaranteed bounded for every format.
              width <= 16_384, height <= 16_384,
              width * height <= 64 * 1024 * 1024
        else { return nil }
        // Header properties alone do not prove the image data
        // decodes, on EITHER path: a truncated/corrupt file must
        // not pass through verbatim as icon.png, and must not be
        // transcoded either — ImageIO will happily synthesize a
        // thumbnail from a header-only dimension bomb (CI run2:
        // 100000x100000 IHDR, no IDAT, returned a 140-byte PNG).
        guard CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            return nil
        }
        let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        if data.starts(with: pngSignature) {
            // Enforce the dimension caps on the DECLARED IHDR size
            // too, not only ImageIO's reported properties: the two
            // can disagree on malformed files, and the declared
            // size is what a downstream decoder will allocate for.
            guard data.count >= 24 else { return nil }
            let declaredWidth = data[16..<20].reduce(0) { ($0 << 8) | Int($1) }
            let declaredHeight = data[20..<24].reduce(0) { ($0 << 8) | Int($1) }
            guard declaredWidth > 0, declaredHeight > 0,
                  declaredWidth <= 16_384, declaredHeight <= 16_384,
                  declaredWidth * declaredHeight <= 64 * 1024 * 1024
            else { return nil }
            // ImageIO is NOT a completeness oracle: CI run3, a
            // PNG truncated to half its bytes still reported
            // statusComplete and produced a thumbnail (solid
            // colour, partial IDAT), so the truncated bytes
            // passed through verbatim as icon.png. Validate the
            // chunk structure ourselves: every chunk in bounds
            // with a correct CRC, at least one IDAT, and a
            // terminal IEND ending exactly at EOF.
            guard Self.isStructurallyCompletePNG(data) else { return nil }
        } else if data.starts(with: [0xFF, 0xD8]) {
            // Same truncation hazard for JPEG transcode: require
            // the EOI marker at EOF.
            guard data.count >= 4, data.suffix(2).elementsEqual([0xFF, 0xD9])
            else { return nil }
        }
        if data.starts(with: pngSignature), width <= 2048, height <= 2048 {
            let probeOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 64,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard CGImageSourceCreateThumbnailAtIndex(
                source, 0, probeOptions as CFDictionary) != nil
            else { return nil }
            return data
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary
        ) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.png.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination), output.length > 0 else { return nil }
        return output as Data
    }

    /// Strict PNG container walk: signature, then chunks of
    /// length(4 BE) + type(4) + data + CRC32(type+data). First
    /// chunk IHDR (13 bytes), at least one IDAT, last chunk IEND
    /// (0 bytes) ending exactly at EOF. Any truncation, overrun
    /// or CRC mismatch fails.
    nonisolated static func isStructurallyCompletePNG(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard bytes.count >= 8 + 12, Array(bytes[0..<8]) == signature else { return false }
        var offset = 8
        var sawIDAT = false
        var isFirst = true
        while offset < bytes.count {
            guard offset + 12 <= bytes.count else { return false }
            let length = bytes[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
            let type = Array(bytes[offset + 4..<offset + 8])
            // length is a signed 31-bit field in the spec.
            guard length >= 0, length <= 0x7FFF_FFFF,
                  offset + 12 + length <= bytes.count
            else { return false }
            let storedCRC = bytes[offset + 8 + length..<offset + 12 + length]
                .reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard pngCRC32(bytes[(offset + 4)..<(offset + 8 + length)]) == storedCRC
            else { return false }
            if isFirst {
                guard type == Array("IHDR".utf8), length == 13 else { return false }
                isFirst = false
            }
            if type == Array("IDAT".utf8) { sawIDAT = true }
            offset += 12 + length
            if type == Array("IEND".utf8) {
                return length == 0 && sawIDAT && offset == bytes.count
            }
        }
        return false
    }

    private nonisolated static func pngCRC32(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    /// Clear at presentation time (a separate turn from the failure
    /// landing) so a repeated identical failure is a real
    /// nil -> text change the view's onChange mirror can see.
    /// Synchronous nil-then-set in one turn coalesces to no change.
    func beginImport() {
        importFailure = nil
        // Stale unmatched list must not pose as the new attempt's.
        unmatchedNames = []
    }

    private func setImportFailure(_ text: String) {
        importFailure = nil
        importFailure = text
        message = nil
    }

    /// Oversize photo pick rejected on disk before any bytes were
    /// read; reports the true size through the same popup path.
    func importOversizedImage(actualBytes: Int) {
        guard !busy else {
            setImportFailure(appearanceString("home_icons.import.dropped_busy"))
            return
        }
        setImportFailure(appearanceErrorText(
            AppearanceError.sizeLimitExceeded(limit: Self.maxIconBytes, actual: actualBytes)
        ))
    }

    /// Photo-library load failure (not user cancellation — the picker
    /// simply returns no item then). Same popup path as file import.
    func importPhotoFailed(_ error: Error) {
        guard !isUserCancelledError(error) else { return }
        if busy {
            setImportFailure(appearanceString("home_icons.import.dropped_busy"))
            return
        }
        setImportFailure(appearanceErrorText(error))
    }

    /// A picked photo landed while the page was busy: say so instead
    /// of silently dropping it.
    func importDroppedWhileBusy() {
        setImportFailure(appearanceString("home_icons.import.dropped_busy"))
    }

    /// Source dialog choice could not present because the page
    /// became busy; nothing was picked yet, so say that instead.
    func importPresentationDroppedWhileBusy() {
        setImportFailure(appearanceString("home_icons.import.busy_retry"))
    }

    /// Reads a multi-file PNG selection and stages every file whose name is a valid bundle ID.
    /// Read+transcode runs off the main actor in chunks with busy
    /// set and progress published: a 100-512 file pack (iCloud
    /// reads can stall per file) must not freeze the UI, and
    /// chunking bounds how much transcoded data waits beside the
    /// draft (an unbounded AsyncStream buffered it all, stage 15).
    func importBatch(_ result: Result<[URL], Error>) async {
        guard !busy else {
            setImportFailure(appearanceString("home_icons.import.dropped_busy"))
            return
        }
        importFailure = nil
        let picked: [URL]
        do {
            picked = try result.get()
        } catch {
            if !isUserCancelledError(error) {
                unmatchedNames = []
                importFailure = appearanceErrorText(error)
            }
            return
        }
        // Selection count cap: beyond the 512 processed files the
        // rest are summarized, never enumerated into memory.
        let urls = Array(picked.prefix(512))
        let overflowCount = picked.count - urls.count
        busy = true
        batchCancelRequested = false
        batchDoneCount = 0
        batchTotalCount = urls.count
        defer {
            busy = false
            batchTask = nil
            batchDoneCount = 0
            batchTotalCount = 0
        }
        let existingBytes = Dictionary(
            draft.items.map { ($0.bundleID.lowercased(), $0.iconPNG.count) },
            uniquingKeysWith: { first, _ in first })
        let friendlyNames = Dictionary(
            apps.map { ($0.bundleID, $0.displayName) },
            uniquingKeysWith: { first, _ in first })
        var state = BatchState(stagedBytes: draft.items.reduce(0) { $0 + $1.iconPNG.count })
        var stagedCount = 0
        var unmatched: [String] = []
        var cancelled = false
        var index = 0
        while index < urls.count {
            if batchCancelRequested { cancelled = true; break }
            let chunk = Array(urls[index..<min(index + 16, urls.count)])
            let chunkState = state
            let task = Task.detached(priority: .userInitiated) {
                Self.processBatch(
                    urls: chunk, existingBytes: existingBytes,
                    friendlyNames: friendlyNames, state: chunkState)
            }
            batchTask = task
            let outcome = await task.value
            state = outcome.state
            for item in outcome.items {
                stagedCount += 1
                if let existing = draft.items.firstIndex(
                    where: { $0.bundleID.lowercased() == item.bundleID.lowercased() }) {
                    draft.items[existing] = item
                } else {
                    draft.items.append(item)
                }
            }
            unmatched.append(contentsOf: outcome.unmatched)
            index += chunk.count
            batchDoneCount = min(index, urls.count)
            if outcome.cancelled { cancelled = true; break }
        }
        if overflowCount > 0 {
            unmatched.append("\u{2026} (+\(overflowCount))")
        }
        message = nil
        unmatchedNames = unmatched
        if cancelled {
            // Partial draft stays, but say so: a cancelled import
            // must not look like the whole pack landed.
            importFailure = appearanceString(
                "home_icons.import.batch_cancelled", stagedCount, urls.count)
            message = nil
        } else if !unmatched.isEmpty {
            // Partial/total batch failure must popup, not only an
            // inline warning under a stale success bar (stage 16).
            importFailure = appearanceString(
                "home_icons.icon.unmatched",
                unmatched.prefix(20).joined(separator: ", ")
                    + (unmatched.count > 20 ? " \u{2026} (+\(unmatched.count - 20))" : ""))
        } else {
            importFailure = nil
        }
    }

    private struct BatchState: Sendable {
        var totalBytes = 0
        var stagedIDs: Set<String> = []
        var stagedBytes: Int
    }

    private struct BatchOutcome: Sendable {
        var items: [IconThemeDraftItem] = []
        var unmatched: [String] = []
        var state: BatchState
        var cancelled = false
    }

    /// Off-main batch chunk preserving order/caps/dedup semantics:
    /// count/total/staged caps, duplicate-ID guard spanning the
    /// whole selection (state threaded across chunks), an ID
    /// claimed only after validation succeeds. Cancellation is
    /// checked per file; already-processed items stay staged.
    private nonisolated static func processBatch(
        urls: [URL], existingBytes: [String: Int],
        friendlyNames: [String: String], state: BatchState
    ) -> BatchOutcome {
        var outcome = BatchOutcome(state: state)
        let cap = 256 * 1024 * 1024
        for url in urls {
            if Task.isCancelled {
                outcome.cancelled = true
                return outcome
            }
            autoreleasepool {
                guard outcome.state.totalBytes <= cap else {
                    outcome.unmatched.append(url.lastPathComponent); return
                }
                let baseName = url.deletingPathExtension().lastPathComponent
                guard IconLayoutEngine.validBundleID(baseName) else {
                    outcome.unmatched.append(url.lastPathComponent); return
                }
                if let size = try? FileManager.default.attributesOfItem(
                    atPath: url.path)[.size] as? Int,
                   size > maxIconBytes {
                    // Saturating: sparse-file sizes must not overflow.
                    outcome.state.totalBytes = size > cap - outcome.state.totalBytes
                        ? cap + 1 : outcome.state.totalBytes + size
                    outcome.unmatched.append(url.lastPathComponent); return
                }
                do {
                    let (name, data) = try appearanceReadPickedData(
                        .success(url), limit: maxIconBytes)
                    outcome.state.totalBytes += data.count
                    guard outcome.state.totalBytes <= cap else {
                        outcome.unmatched.append(name); return
                    }
                    guard let png = normalizedIconPNG(data),
                          png.count <= maxIconBytes
                    else { outcome.unmatched.append(name); return }
                    let overwrittenBytes = existingBytes[baseName.lowercased()] ?? 0
                    guard outcome.state.stagedBytes - overwrittenBytes + png.count
                            <= cap
                    else { outcome.unmatched.append(name); return }
                    guard outcome.state.stagedIDs.insert(baseName.lowercased()).inserted else {
                        outcome.unmatched.append(name); return
                    }
                    outcome.state.stagedBytes += png.count - overwrittenBytes
                    let friendly = friendlyNames[baseName]
                        ?? IconLayoutEngine.friendlyName(for: baseName)
                    outcome.items.append(IconThemeDraftItem(
                        bundleID: baseName, title: friendly, iconPNG: png))
                } catch {
                    outcome.unmatched.append(url.lastPathComponent)
                }
            }
        }
        return outcome
    }

    func clearPendingImage() {
        pendingImage = nil
        pendingImageName = ""
    }

    // MARK: Draft Editing

    func stage(bundleID: String, title: String, iconPNG: Data) {
        guard !busy else { return }
        failure = nil
        let cleanID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard IconLayoutEngine.validBundleID(cleanID) else {
            failure = appearanceString("appearance.error.invalid_bundle_id", cleanID)
            return
        }
        guard !cleanTitle.isEmpty else {
            failure = appearanceString("appearance.error.invalid_icon_title", title)
            return
        }
        guard !iconPNG.isEmpty else {
            failure = appearanceString("appearance.error.invalid_icon_image")
            return
        }
        // Whole-draft staged cap also binds single staging
        // (stage 10); overwriting frees the old item's bytes.
        let existingBytes = draft.items
            .first(where: { $0.bundleID.lowercased() == cleanID.lowercased() })?.iconPNG.count ?? 0
        let draftBytes = draft.items.reduce(0) { $0 + $1.iconPNG.count }
        guard draftBytes - existingBytes + iconPNG.count <= 256 * 1024 * 1024 else {
            failure = appearanceErrorText(AppearanceError.sizeLimitExceeded(
                limit: 256 * 1024 * 1024,
                actual: draftBytes - existingBytes + iconPNG.count))
            return
        }
        let item = IconThemeDraftItem(bundleID: cleanID, title: cleanTitle, iconPNG: iconPNG)
        if let index = draft.items.firstIndex(where: { $0.bundleID.lowercased() == cleanID.lowercased() }) {
            draft.items[index] = item
        } else {
            draft.items.append(item)
        }
        failure = nil
        // A new draft edit invalidates any stale success bar; the
        // partial-failure warning stays until apply/discard/load —
        // its uncommitted remainder is still in the draft.
        message = nil
    }

    /// Batch stage: matches each PNG file name against a bundle ID. Returns the names that
    /// could not be matched so the page can list them instead of silently dropping files.
    @discardableResult
    func stageBatch(fileNames: [String], payloads: [String: Data]) -> [String] {
        var stagedIDs: Set<String> = []
        var stagedBytes = draft.items.reduce(0) { $0 + $1.iconPNG.count }
        return stageBatch(
            fileNames: fileNames, payloads: payloads,
            stagedIDs: &stagedIDs, stagedBytes: &stagedBytes)
    }

    /// `stagedIDs` is threaded by the streaming batch importer so
    /// duplicate bundle IDs across files are caught for the whole
    /// selection; an ID is claimed only after validation succeeds,
    /// so a valid file still stages if an earlier same-ID file was
    /// junk. Pre-existing draft items may still be overwritten.
    @discardableResult
    func stageBatch(
        fileNames: [String], payloads: [String: Data],
        stagedIDs: inout Set<String>, stagedBytes: inout Int,
        byteLimit: Int = 256 * 1024 * 1024
    ) -> [String] {
        guard !busy else { return [] }
        var unmatched: [String] = []
        for name in fileNames {
            let base = (name as NSString).deletingPathExtension
            guard let data = payloads[name], !data.isEmpty else {
                unmatched.append(name)
                continue
            }
            guard IconLayoutEngine.validBundleID(base) else {
                unmatched.append(name)
                continue
            }
            // Same honesty as single import: a renamed JPEG/junk
            // .png must not be staged verbatim as icon.png.
            // Undecodable files are reported unmatched, not dropped
            // silently and not written.
            guard let png = Self.normalizedIconPNG(data),
                  png.count <= Self.maxIconBytes else {
                unmatched.append(name)
                continue
            }
            // Transcoded PNGs are held in the draft: cap staged
            // bytes, not just input bytes (a small noisy JPEG can
            // expand several-fold as PNG; stage 9). Checked before
            // claiming the ID so a smaller same-ID file can stage.
            let overwrittenBytes = draft.items
                .first(where: { $0.bundleID.lowercased() == base.lowercased() })?.iconPNG.count ?? 0
            guard stagedBytes - overwrittenBytes + png.count <= byteLimit else {
                unmatched.append(name)
                continue
            }
            // Two files mapping to one bundle ID: the second must
            // not silently overwrite the first in the draft.
            guard stagedIDs.insert(base.lowercased()).inserted else {
                unmatched.append(name)
                continue
            }
            let friendly = apps.first(where: { $0.bundleID == base })?.displayName
                ?? IconLayoutEngine.friendlyName(for: base)
            stage(bundleID: base, title: friendly, iconPNG: png)
            // stage() can still refuse (whole-draft cap): only
            // account bytes when the item actually landed.
            if draft.items.contains(where: {
                $0.bundleID.lowercased() == base.lowercased() && $0.iconPNG == png
            }) {
                stagedBytes += png.count - overwrittenBytes
            } else {
                unmatched.append(name)
            }
        }
        return unmatched
    }

    /// Free-form rename while the user types. Blank or malformed values are reported through
    /// `draftProblem` and block the commit instead of being silently rewritten.
    func rename(_ item: IconThemeDraftItem, to newTitle: String) {
        guard !busy else { return }
        guard let index = draft.items.firstIndex(where: { $0.bundleID == item.bundleID }) else { return }
        draft.items[index].title = newTitle
        message = nil
    }

    /// First reason the staged draft cannot be committed. `nil` means the engine will accept it.
    var draftProblem: String? {
        for item in draft.items {
            let cleanID = item.bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard IconLayoutEngine.validBundleID(cleanID) else {
                return appearanceString("appearance.error.invalid_bundle_id", item.bundleID)
            }
            let cleanTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTitle.isEmpty else {
                return appearanceString("appearance.error.invalid_icon_title", item.title)
            }
            guard !item.iconPNG.isEmpty else {
                return appearanceString("appearance.error.invalid_icon_image")
            }
        }
        return nil
    }

    func removeDraftItem(_ item: IconThemeDraftItem) {
        guard !busy else { return }
        draft.items.removeAll { $0.bundleID == item.bundleID }
        message = nil
    }

    func discard() {
        guard !busy else { return }
        draft = IconThemeDraft()
        pendingImage = nil
        pendingImageName = ""
        unmatchedNames = []
        importFailure = nil
        failure = nil
        message = nil
        partialFailure = nil
    }

    nonisolated static let maxIconBytes = 24 * 1024 * 1024

    // MARK: Device Writes

    func apply() async {
        guard canApply else {
            if !authorized { failure = appearanceString("appearance.authorization.required") }
            else if let problem = draftProblem { failure = problem }
            return
        }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        partialFailure = nil

        let items = draft.items.map {
            IconThemeItem(
                bundleID: $0.bundleID.trimmingCharacters(in: .whitespacesAndNewlines),
                title: $0.title.trimmingCharacters(in: .whitespacesAndNewlines),
                iconPNG: $0.iconPNG
            )
        }
        let hideOriginal = draft.hideOriginal
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        var pendingPartial: String?
        var independentlyVerified: Set<String> = []
        do {
            let receipt: IconThemeBatchReceipt
            if items.count == 1, let single = items.first {
                let applied = try await services.iconTheme.apply(
                    bundleID: single.bundleID,
                    title: single.title,
                    iconPNG: single.iconPNG,
                    hideOriginal: hideOriginal
                )
                receipt = IconThemeBatchReceipt(applied: [applied])
            } else {
                receipt = try await services.iconTheme.applyBatch(items, hideOriginal: hideOriginal)
            }

            // Independently reread every committed WebClip icon, then the final IconState.plist,
            // before anything is reported as written.
            for (index, applied) in receipt.applied.enumerated() {
                let icon = try await services.rereadWebClipIconDigest(webclipID: applied.record.webclipID)
                guard icon == applied.verifiedIconSHA256 else {
                    throw AppearanceVerifyFailure.iconDigestMismatch
                }
                if index == receipt.applied.count - 1 {
                    let layout = try await services.rereadSpringBoardIconStateDigest()
                    guard layout == applied.verifiedIconStateSHA256 else {
                        throw AppearanceVerifyFailure.layoutDigestMismatch
                    }
                }
                independentlyVerified.insert(applied.record.bundleID)
            }

            if receipt.succeededAll {
                draft.items = []
                pendingMessage = appearanceString("home_icons.icon.applied", receipt.applied.count)
            } else {
                // Keep the uncommitted remainder so the user can retry or discard it.
                let committed = Set(receipt.applied.map(\.record.bundleID))
                draft.items.removeAll { committed.contains($0.bundleID) }
                let failedID = receipt.failedItem?.bundleID ?? ""
                let reason = receipt.failureMessage ?? appearanceString("appearance.error.generic", "")
                pendingPartial = appearanceString("home_icons.icon.partial", receipt.applied.count, failedID, reason)
                pendingFailure = pendingPartial
            }
        } catch is CancellationError {
            draft.items.removeAll { independentlyVerified.contains($0.bundleID) }
            wasCancelled = true
        } catch {
            draft.items.removeAll { independentlyVerified.contains($0.bundleID) }
            pendingFailure = appearanceErrorText(error)
        }

        await reloadAfterWrite(suppressFailure: wasCancelled || pendingFailure != nil)
        partialFailure = pendingPartial
        if let pendingFailure {
            failure = pendingFailure
            message = nil
        } else if !wasCancelled {
            message = pendingMessage
        }
    }

    func restore(_ record: ThemedIconRecord) async {
        guard !busy else { return }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        partialFailure = nil
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        do {
            try await services.iconTheme.restore(record)
            let remaining = try await services.iconTheme.loadRecords()
            guard !remaining.contains(where: { $0.id == record.id }) else {
                throw AppearanceVerifyFailure.recordStillPresent
            }
            pendingMessage = appearanceString("home_icons.icon.restored", record.bundleID)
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

    func restoreAll(mode: IconThemeRestoreMode) async {
        guard !busy else { return }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        partialFailure = nil
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        do {
            try await services.iconTheme.restoreAll(mode: mode)
            let remaining = try await services.iconTheme.loadRecords()
            guard remaining.isEmpty else {
                throw AppearanceVerifyFailure.recordStillPresent
            }
            pendingMessage = appearanceString("home_icons.icon.restored_all")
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

    // MARK: Post-write Reload

    /// Refreshes the read-only state after a device write. A reload failure never overwrites
    /// the outcome of the write itself.
    private func reloadAfterWrite(suppressFailure: Bool = false) async {
        guard let services else { return }
        do {
            let scanned = try await services.iconTheme.scanHomeScreenApps()
            let loadedRecords = try await services.iconTheme.loadRecords()
            apps = scanned
            records = loadedRecords
            hasOriginalBackup = await services.iconTheme.hasOriginalLayoutBackup()
            thumbnails = await services.iconTheme.thumbnailData(for: loadedRecords)
            loaded = true
        } catch {
            if !suppressFailure, failure == nil, !(error is CancellationError) {
                failure = appearanceErrorText(error)
            }
        }
    }
}
