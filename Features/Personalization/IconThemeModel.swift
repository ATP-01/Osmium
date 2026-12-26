// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

/// One staged icon replacement. Nothing here touches the device until `apply()` runs.
struct IconThemeDraftItem: Identifiable, Equatable {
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
    private(set) var failure: String?
    private(set) var message: String?

    var draft = IconThemeDraft()

    /// Image read from the file importer but not yet staged. Stays local until `stage(...)`.
    private(set) var pendingImage: Data?
    private(set) var pendingImageName = ""
    /// PNG file names from a batch import that could not be matched to a bundle ID.
    private(set) var unmatchedNames: [String] = []
    /// Reason the last import attempt failed. Never replaced by a generic message.
    private(set) var importFailure: String?

    /// Partial batch result. Applied items stay committed and restorable; the failed item and
    /// its real reason are surfaced so the remaining draft can be retried or discarded.
    private(set) var partialFailure: String?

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
            var thumbs: [UUID: Data] = [:]
            for record in loadedRecords {
                if let data = try? await services.iconTheme.thumbnailData(for: record) {
                    thumbs[record.id] = data
                }
            }
            thumbnails = thumbs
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

    /// Reads one picked image into the page draft. Nothing is written to the device.
    func importSingleImage(_ result: Result<URL, Error>) {
        guard !busy else { return }
        importFailure = nil
        do {
            let (name, data) = try appearanceReadPickedData(result, limit: Self.maxIconBytes)
            pendingImage = data
            pendingImageName = name
            importFailure = nil
        } catch {
            if !isUserCancelledError(error) {
                importFailure = appearanceErrorText(error)
            }
        }
    }

    /// Reads a multi-file PNG selection and stages every file whose name is a valid bundle ID.
    func importBatch(_ result: Result<[URL], Error>) {
        guard !busy else { return }
        importFailure = nil
        do {
            let urls = try result.get()
            var payloads: [String: Data] = [:]
            var names: [String] = []
            for url in urls {
                let (name, data) = try appearanceReadPickedData(.success(url), limit: Self.maxIconBytes)
                payloads[name] = data
                names.append(name)
            }
            unmatchedNames = stageBatch(fileNames: names, payloads: payloads)
            importFailure = nil
        } catch {
            if !isUserCancelledError(error) {
                unmatchedNames = []
                importFailure = appearanceErrorText(error)
            }
        }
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
        let item = IconThemeDraftItem(bundleID: cleanID, title: cleanTitle, iconPNG: iconPNG)
        if let index = draft.items.firstIndex(where: { $0.bundleID == cleanID }) {
            draft.items[index] = item
        } else {
            draft.items.append(item)
        }
        failure = nil
        partialFailure = nil
    }

    /// Batch stage: matches each PNG file name against a bundle ID. Returns the names that
    /// could not be matched so the page can list them instead of silently dropping files.
    @discardableResult
    func stageBatch(fileNames: [String], payloads: [String: Data]) -> [String] {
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
            let friendly = apps.first(where: { $0.bundleID == base })?.displayName
                ?? IconLayoutEngine.friendlyName(for: base)
            stage(bundleID: base, title: friendly, iconPNG: data)
        }
        return unmatched
    }

    /// Free-form rename while the user types. Blank or malformed values are reported through
    /// `draftProblem` and block the commit instead of being silently rewritten.
    func rename(_ item: IconThemeDraftItem, to newTitle: String) {
        guard !busy else { return }
        guard let index = draft.items.firstIndex(where: { $0.bundleID == item.bundleID }) else { return }
        draft.items[index].title = newTitle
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

    static let maxIconBytes = 24 * 1024 * 1024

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
            var thumbs: [UUID: Data] = [:]
            for record in loadedRecords {
                if let data = try? await services.iconTheme.thumbnailData(for: record) {
                    thumbs[record.id] = data
                }
            }
            thumbnails = thumbs
            loaded = true
        } catch {
            if !suppressFailure, failure == nil, !(error is CancellationError) {
                failure = appearanceErrorText(error)
            }
        }
    }
}
