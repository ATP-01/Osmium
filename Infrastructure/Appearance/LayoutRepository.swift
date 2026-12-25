// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (Sources/Core/HomeOrganizerStore.swift — applyPlan / restoreSnapshot / restoreOriginal).
// Integrated with caller-authorized system location access and Osmium Blob/Version/Journal stores.
import Foundation

public actor LayoutRepository: LayoutRepositoryProtocol {
    private static let iconStateFileName = "IconState.plist"
    private static let desiredIconStateFileName = "DesiredIconState.plist"
    private static let maxAutoBackups = 25

    private struct OriginalBaselineRecord: Codable, Sendable {
        let iconStateBlobDigest: String
        let desiredIconStateBlobDigest: String?
        let pinnedVersionID: UUID
        let createdAt: Date
    }

    private let authorizer: any AppearanceLocationAuthorizer
    private let storageDirectory: URL
    private let recorder: AppearanceJournalRecorder
    private let beforeWriteHook: (@Sendable (String) throws -> Void)?

    private var snapshotsIndexURL: URL {
        storageDirectory.appendingPathComponent("snapshots.json")
    }

    private var originalBaselineURL: URL {
        storageDirectory.appendingPathComponent("original-baseline.json")
    }

    public init(
        authorizer: any AppearanceLocationAuthorizer,
        storageDirectory: URL,
        persistence: AppearancePersistence,
        beforeWriteHook: (@Sendable (String) throws -> Void)? = nil
    ) {
        self.authorizer = authorizer
        self.storageDirectory = storageDirectory.standardizedFileURL
        self.recorder = AppearanceJournalRecorder(persistence: persistence)
        self.beforeWriteHook = beforeWriteHook
    }

    // MARK: - Read & Preview (Non-mutating)

    public func scanPages() async throws -> [HomePageSummary] {
        try await authorizer.withAuthorizedRoot(for: .springBoard) { root in
            let iconURL = root.appendingPathComponent(Self.iconStateFileName)
            guard let raw = try AppearanceFileIO.readOptional(at: iconURL) else {
                throw AppearanceError.ioFailed("IconState.plist not found.")
            }
            let dict = try AppearanceFileIO.readPlistDictionary(raw, at: iconURL)
            guard let iconLists = dict["iconLists"] as? [[Any]] else {
                return []
            }
            return iconLists.enumerated().map { idx, page in
                var loose: [HomeScreenApp] = []
                var folderCount = 0
                var folderAppCount = 0
                var widgetCount = 0
                var slots: [HomePageSlot] = []
                for item in page {
                    if let bid = item as? String {
                        loose.append(HomeScreenApp(bundleID: bid, displayName: IconLayoutEngine.friendlyName(for: bid)))
                        slots.append(.app)
                    } else if IconLayoutEngine.isFolder(item) {
                        folderCount += 1
                        let count = IconLayoutEngine.extractApps(from: item).count
                        folderAppCount += count
                        slots.append(.folder(max(1, min(IconLayoutEngine.iconsPerFolderPage, count))))
                    } else if IconLayoutEngine.isWidget(item) {
                        widgetCount += 1
                        slots.append(.widget(IconLayoutEngine.cellSpan(item)))
                    }
                }
                return HomePageSummary(
                    index: idx,
                    looseApps: loose,
                    folderCount: folderCount,
                    folderAppCount: folderAppCount,
                    widgetCount: widgetCount,
                    slots: slots
                )
            }
        }
    }

    public func collectApps(on pages: [Int], includeFolders: Bool) async throws -> [HomeScreenApp] {
        let selected = Set(pages)
        return try await authorizer.withAuthorizedRoot(for: .springBoard) { root in
            let iconURL = root.appendingPathComponent(Self.iconStateFileName)
            guard let raw = try AppearanceFileIO.readOptional(at: iconURL) else {
                throw AppearanceError.ioFailed("IconState.plist not found.")
            }
            let dict = try AppearanceFileIO.readPlistDictionary(raw, at: iconURL)
            guard let iconLists = dict["iconLists"] as? [[Any]] else {
                return []
            }
            var result: [HomeScreenApp] = []
            for (idx, page) in iconLists.enumerated() where selected.contains(idx) {
                for item in page {
                    if let bid = item as? String {
                        result.append(HomeScreenApp(bundleID: bid, displayName: IconLayoutEngine.friendlyName(for: bid)))
                    } else if includeFolders, IconLayoutEngine.isFolder(item) {
                        for bid in IconLayoutEngine.extractApps(from: item) {
                            result.append(HomeScreenApp(bundleID: bid, displayName: IconLayoutEngine.friendlyName(for: bid)))
                        }
                    }
                }
            }
            return result
        }
    }

    public func buildQuickPlan(
        _ action: LayoutActionKind,
        descending: Bool,
        selectedPages: [Int]
    ) async throws -> LayoutPlan {
        let sortedPages = selectedPages.sorted()
        guard !sortedPages.isEmpty else {
            throw AppearanceError.emptyPageSelection
        }
        let includeFolders = (action == .dissolve)
        var apps = try await collectApps(on: sortedPages, includeFolders: includeFolders)
        if action == .sort {
            apps.sort { a, b in
                let cmp = a.displayName.localizedStandardCompare(b.displayName)
                return descending ? (cmp == .orderedDescending) : (cmp == .orderedAscending)
            }
        }
        let summary: String
        switch action {
        case .sort:
            summary = descending ? "Sort apps (Z -> A)" : "Sort apps (A -> Z)"
        case .dissolve:
            summary = "Dissolve all folders on selected pages"
        case .group:
            summary = "Group apps into folders"
        case .none:
            summary = ""
        }
        return LayoutPlan(
            action: action,
            descending: descending,
            dissolveFolders: action == .dissolve,
            selectedPages: sortedPages,
            folders: [],
            remainingLoose: apps,
            summaryText: summary
        )
    }

    /// Pure simulation: computes packed preview pages without modifying files, versions, or journals.
    public func previewPlan(_ plan: LayoutPlan) async throws -> [HomePageSummary] {
        let current = try await scanPages()
        return IconLayoutEngine.simulatePreviewPages(plan: plan, currentPages: current)
    }

    // MARK: - Apply Plan (Strict Icon Multiset & Widget Conservation + Osmium Version/Journal)

    public func applyPlan(_ plan: LayoutPlan) async throws -> LayoutApplyReceipt {
        guard plan.action != .none else {
            throw AppearanceError.invalidLayoutStructure("Cannot apply a no-op layout plan.")
        }
        return try await recorder.withLock(assetID: AppearanceAssetIDs.springBoardLayout) {
            try await self.applyPlanLocked(plan)
        }
    }

    /// Validates an externally constructed candidate `IconState.plist` payload against the live
    /// layout's exact icon multiset, widget count, and structure before committing through the
    /// same Osmium backup/journal/verification pipeline.
    public func applyValidatedLayoutData(
        _ candidateIconStateData: Data,
        note: String? = nil
    ) async throws -> LayoutApplyReceipt {
        try await recorder.withLock(assetID: AppearanceAssetIDs.springBoardLayout) {
            try await self.applyValidatedLayoutDataLocked(candidateIconStateData, note: note)
        }
    }

    private func applyPlanLocked(_ plan: LayoutPlan) async throws -> LayoutApplyReceipt {
        let (origRaw, origDesiredRaw, encodedNext, pageCount, appCount, widgetCount) = try await authorizer.withAuthorizedRoot(
            for: .springBoard
        ) { root -> (Data, Data?, Data, Int, Int, Int) in
            let iconURL = root.appendingPathComponent(Self.iconStateFileName)
            let desiredURL = root.appendingPathComponent(Self.desiredIconStateFileName)
            guard let raw = try AppearanceFileIO.readOptional(at: iconURL) else {
                throw AppearanceError.ioFailed("IconState.plist not found.")
            }
            let desiredRaw = try AppearanceFileIO.readOptional(at: desiredURL)
            let origDict = try AppearanceFileIO.readPlistDictionary(raw, at: iconURL)
            guard var iconLists = origDict["iconLists"] as? [[Any]] else {
                throw AppearanceError.invalidLayoutStructure("IconState.plist has no pages.")
            }

            let selectedSet = Set(plan.selectedPages).filter { $0 >= 0 && $0 < iconLists.count }
            guard !selectedSet.isEmpty else {
                throw AppearanceError.emptyPageSelection
            }
            let sortedSelected = selectedSet.sorted()

            var widgets: [Any] = []
            var existingFolders: [Any] = []
            var pool: [String] = []

            for pageIdx in sortedSelected {
                for item in iconLists[pageIdx] {
                    if let bid = item as? String {
                        pool.append(bid)
                    } else if IconLayoutEngine.isFolder(item) {
                        if plan.action == .dissolve || plan.dissolveFolders {
                            pool.append(contentsOf: IconLayoutEngine.extractApps(from: item))
                        } else {
                            existingFolders.append(item)
                        }
                    } else {
                        widgets.append(item)
                    }
                }
            }

            var newItems: [Any] = widgets
            switch plan.action {
            case .dissolve:
                newItems += pool
            case .sort:
                let sortedApps = pool.sorted { a, b in
                    let na = IconLayoutEngine.friendlyName(for: a)
                    let nb = IconLayoutEngine.friendlyName(for: b)
                    let cmp = na.localizedStandardCompare(nb)
                    return plan.descending ? (cmp == .orderedDescending) : (cmp == .orderedAscending)
                }
                newItems += existingFolders + sortedApps
            case .group:
                // Strict conservation: consume only apps actually present in `pool`, each at most once.
                var remainingCounts: [String: Int] = [:]
                for bid in pool {
                    remainingCounts[bid, default: 0] += 1
                }
                let orderedFolders = IconLayoutEngine.sortFoldersByNameLength(plan.folders)
                var builtFolders: [Any] = []
                for folder in orderedFolders {
                    var picked: [String] = []
                    for app in folder.apps {
                        if let count = remainingCounts[app.bundleID], count > 0 {
                            remainingCounts[app.bundleID] = count - 1
                            picked.append(app.bundleID)
                        }
                    }
                    if !picked.isEmpty {
                        builtFolders.append(IconLayoutEngine.makeFolderDict(name: folder.name, bundleIDs: picked))
                    }
                }
                var leftover: [String] = []
                for bid in pool {
                    if let count = remainingCounts[bid], count > 0 {
                        remainingCounts[bid] = count - 1
                        leftover.append(bid)
                    }
                }
                newItems += builtFolders + existingFolders + leftover
            case .none:
                break
            }

            let packed = IconLayoutEngine.packIntoPages(newItems)
            var packCursor = 0
            for pageIdx in sortedSelected {
                iconLists[pageIdx] = packCursor < packed.count ? packed[packCursor] : []
                packCursor += 1
            }
            while packCursor < packed.count {
                iconLists.append(packed[packCursor])
                packCursor += 1
            }
            iconLists = iconLists.filter { !$0.isEmpty }

            var nextDict = origDict
            nextDict["iconLists"] = iconLists

            // Strict conservation & structure check BEFORE any disk mutation.
            try IconLayoutEngine.validateConservation(original: origDict, candidate: nextDict)

            let encoded = try AppearanceFileIO.encodeBinaryPlist(nextDict)
            let roundTripped = try AppearanceFileIO.readPlistDictionary(encoded, at: iconURL)
            try IconLayoutEngine.validateConservation(original: origDict, candidate: roundTripped)

            let appsTotal = IconLayoutEngine.allAppMultiset(in: roundTripped).values.reduce(0, +)
            let widgetsTotal = IconLayoutEngine.widgetCount(in: iconLists)
            return (raw, desiredRaw, encoded, iconLists.count, appsTotal, widgetsTotal)
        }

        return try await commitLayoutData(
            origRaw: origRaw,
            origDesiredRaw: origDesiredRaw,
            targetIconStateRaw: encodedNext,
            targetDesiredRaw: origDesiredRaw != nil ? encodedNext : nil,
            backupDirection: .preWriteBackup,
            commitDirection: .postWriteCommit,
            recordAutoSnapshotLabel: autoBackupLabel(for: plan),
            note: plan.summaryText.isEmpty ? "Apply layout plan (\(plan.action.rawValue))" : plan.summaryText,
            expectedPageCount: pageCount,
            expectedAppCount: appCount,
            expectedWidgetCount: widgetCount
        )
    }

    private func applyValidatedLayoutDataLocked(
        _ candidateIconStateData: Data,
        note: String?
    ) async throws -> LayoutApplyReceipt {
        let (origRaw, origDesiredRaw, encodedNext, pageCount, appCount, widgetCount) = try await authorizer.withAuthorizedRoot(
            for: .springBoard
        ) { root -> (Data, Data?, Data, Int, Int, Int) in
            let iconURL = root.appendingPathComponent(Self.iconStateFileName)
            let desiredURL = root.appendingPathComponent(Self.desiredIconStateFileName)
            guard let raw = try AppearanceFileIO.readOptional(at: iconURL) else {
                throw AppearanceError.ioFailed("IconState.plist not found.")
            }
            let desiredRaw = try AppearanceFileIO.readOptional(at: desiredURL)
            let origDict = try AppearanceFileIO.readPlistDictionary(raw, at: iconURL)
            let candidateDict = try AppearanceFileIO.readPlistDictionary(candidateIconStateData, at: iconURL)

            try IconLayoutEngine.validateConservation(original: origDict, candidate: candidateDict)

            let encoded = try AppearanceFileIO.encodeBinaryPlist(candidateDict)
            let roundTripped = try AppearanceFileIO.readPlistDictionary(encoded, at: iconURL)
            try IconLayoutEngine.validateConservation(original: origDict, candidate: roundTripped)

            let nextLists = (roundTripped["iconLists"] as? [[Any]]) ?? []
            let appsTotal = IconLayoutEngine.allAppMultiset(in: roundTripped).values.reduce(0, +)
            let widgetsTotal = IconLayoutEngine.widgetCount(in: nextLists)
            return (raw, desiredRaw, encoded, nextLists.count, appsTotal, widgetsTotal)
        }

        return try await commitLayoutData(
            origRaw: origRaw,
            origDesiredRaw: origDesiredRaw,
            targetIconStateRaw: encodedNext,
            targetDesiredRaw: origDesiredRaw != nil ? encodedNext : nil,
            backupDirection: .preWriteBackup,
            commitDirection: .postWriteCommit,
            recordAutoSnapshotLabel: "Auto Backup · Validated Layout Edit",
            note: note ?? "Apply validated layout edit",
            expectedPageCount: pageCount,
            expectedAppCount: appCount,
            expectedWidgetCount: widgetCount
        )
    }

    // MARK: - Snapshots & Restore

    public func saveSnapshot(name: String) async throws -> LayoutSnapshot {
        try await recorder.withLock(assetID: AppearanceAssetIDs.springBoardLayout) {
            try await self.saveSnapshotLocked(name: name)
        }
    }

    private func saveSnapshotLocked(name: String) async throws -> LayoutSnapshot {
        let (raw, desiredRaw, pageCount, appCount) = try await authorizer.withAuthorizedRoot(
            for: .springBoard
        ) { root -> (Data, Data?, Int, Int) in
            let iconURL = root.appendingPathComponent(Self.iconStateFileName)
            let desiredURL = root.appendingPathComponent(Self.desiredIconStateFileName)
            guard let raw = try AppearanceFileIO.readOptional(at: iconURL) else {
                throw AppearanceError.ioFailed("IconState.plist not found.")
            }
            let desiredRaw = try AppearanceFileIO.readOptional(at: desiredURL)
            let dict = try AppearanceFileIO.readPlistDictionary(raw, at: iconURL)
            let pages = (dict["iconLists"] as? [[Any]])?.count ?? 0
            let apps = IconLayoutEngine.allAppMultiset(in: dict).values.reduce(0, +)
            return (raw, desiredRaw, pages, apps)
        }

        let iconBlob = try await recorder.persistence.blobStore.store(data: raw)
        let desiredBlob = try await recorder.storeOptionalBlob(desiredRaw)
        let taskID = UUID()
        var entries = [
            VersionEntry(
                relativePath: Self.iconStateFileName,
                existed: true,
                blobDigest: iconBlob.digest,
                bytes: iconBlob.bytes
            )
        ]
        if desiredRaw != nil {
            entries.append(
                VersionEntry(
                    relativePath: Self.desiredIconStateFileName,
                    existed: true,
                    blobDigest: desiredBlob.digest,
                    bytes: desiredBlob.bytes
                )
            )
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "Snapshot" : trimmed
        let version = try await recorder.recordVersion(
            assetID: AppearanceAssetIDs.springBoardLayout,
            primaryRelativePath: Self.iconStateFileName,
            direction: .preWriteBackup,
            taskID: taskID,
            entries: entries,
            note: "Manual snapshot: \(finalName)",
            pinIfFirst: false
        )

        let snap = LayoutSnapshot(
            id: UUID(),
            name: finalName,
            createdAt: Date(),
            pageCount: pageCount,
            appCount: appCount,
            isAuto: false,
            iconStateBlobDigest: iconBlob.digest,
            desiredIconStateBlobDigest: desiredBlob.digest,
            versionID: version.id
        )
        var list = try loadSnapshotsInternal()
        list.insert(snap, at: 0)
        try saveSnapshotsInternal(list)
        return snap
    }

    public func listSnapshots() async throws -> [LayoutSnapshot] {
        try loadSnapshotsInternal()
    }

    public func deleteSnapshot(_ snapshotID: UUID) async throws {
        try await recorder.withLock(assetID: AppearanceAssetIDs.springBoardLayout) {
            try await self.deleteSnapshotLocked(snapshotID)
        }
    }

    /// Keeps the snapshot index read-modify-write in one actor hop inside the asset lock.
    private func deleteSnapshotLocked(_ snapshotID: UUID) throws {
        let list = try loadSnapshotsInternal().filter { $0.id != snapshotID }
        try saveSnapshotsInternal(list)
    }

    public func restoreSnapshot(_ snapshotID: UUID) async throws -> LayoutApplyReceipt {
        try await recorder.withLock(assetID: AppearanceAssetIDs.springBoardLayout) {
            try await self.restoreSnapshotLocked(snapshotID)
        }
    }

    private func restoreSnapshotLocked(_ snapshotID: UUID) async throws -> LayoutApplyReceipt {
        let list = try loadSnapshotsInternal()
        guard let snap = list.first(where: { $0.id == snapshotID }) else {
            throw AppearanceError.snapshotNotFound(snapshotID)
        }

        let targetRaw = try await recorder.persistence.blobStore.read(digest: snap.iconStateBlobDigest)
        let targetDesiredRaw: Data?
        if let desiredDigest = snap.desiredIconStateBlobDigest {
            targetDesiredRaw = try await recorder.persistence.blobStore.read(digest: desiredDigest)
        } else {
            targetDesiredRaw = nil
        }

        let (origRaw, origDesiredRaw, pageCount, appCount, widgetCount) = try await authorizer.withAuthorizedRoot(
            for: .springBoard
        ) { root -> (Data, Data?, Int, Int, Int) in
            let iconURL = root.appendingPathComponent(Self.iconStateFileName)
            let desiredURL = root.appendingPathComponent(Self.desiredIconStateFileName)
            let snapDict = try AppearanceFileIO.readPlistDictionary(targetRaw, at: iconURL)
            guard let snapLists = snapDict["iconLists"] as? [[Any]], !snapLists.isEmpty else {
                throw AppearanceError.invalidLayoutStructure("Snapshot IconState.plist has no pages.")
            }
            if let targetDesiredRaw {
                _ = try AppearanceFileIO.readPlistDictionary(targetDesiredRaw, at: desiredURL)
            }
            guard let currentRaw = try AppearanceFileIO.readOptional(at: iconURL) else {
                throw AppearanceError.ioFailed("Current IconState.plist not found.")
            }
            let currentDesiredRaw = try AppearanceFileIO.readOptional(at: desiredURL)
            let apps = IconLayoutEngine.allAppMultiset(in: snapDict).values.reduce(0, +)
            let widgets = IconLayoutEngine.widgetCount(in: snapLists)
            return (currentRaw, currentDesiredRaw, snapLists.count, apps, widgets)
        }

        let resolvedTargetDesired: Data? = targetDesiredRaw ?? (origDesiredRaw != nil ? targetRaw : nil)
        return try await commitLayoutData(
            origRaw: origRaw,
            origDesiredRaw: origDesiredRaw,
            targetIconStateRaw: targetRaw,
            targetDesiredRaw: resolvedTargetDesired,
            backupDirection: .preRestoreBackup,
            commitDirection: .restoreCommit,
            recordAutoSnapshotLabel: nil,
            note: "Restore snapshot '\(snap.name)'",
            expectedPageCount: pageCount,
            expectedAppCount: appCount,
            expectedWidgetCount: widgetCount
        )
    }

    public func hasOriginalBaseline() async -> Bool {
        (try? loadOriginalBaseline()) != nil
    }

    public func restoreOriginal() async throws -> LayoutApplyReceipt {
        try await recorder.withLock(assetID: AppearanceAssetIDs.springBoardLayout) {
            try await self.restoreOriginalLocked()
        }
    }

    private func restoreOriginalLocked() async throws -> LayoutApplyReceipt {
        guard let baseline = try loadOriginalBaseline() else {
            throw AppearanceError.originalBackupMissing
        }
        let targetRaw = try await recorder.persistence.blobStore.read(digest: baseline.iconStateBlobDigest)
        let targetDesiredRaw: Data?
        if let desiredDigest = baseline.desiredIconStateBlobDigest {
            targetDesiredRaw = try await recorder.persistence.blobStore.read(digest: desiredDigest)
        } else {
            targetDesiredRaw = nil
        }

        let (origRaw, origDesiredRaw, pageCount, appCount, widgetCount) = try await authorizer.withAuthorizedRoot(
            for: .springBoard
        ) { root -> (Data, Data?, Int, Int, Int) in
            let iconURL = root.appendingPathComponent(Self.iconStateFileName)
            let desiredURL = root.appendingPathComponent(Self.desiredIconStateFileName)
            let baselineDict = try AppearanceFileIO.readPlistDictionary(targetRaw, at: iconURL)
            guard let lists = baselineDict["iconLists"] as? [[Any]], !lists.isEmpty else {
                throw AppearanceError.invalidLayoutStructure("Original backup IconState.plist is malformed.")
            }
            if let targetDesiredRaw {
                _ = try AppearanceFileIO.readPlistDictionary(targetDesiredRaw, at: desiredURL)
            }
            guard let currentRaw = try AppearanceFileIO.readOptional(at: iconURL) else {
                throw AppearanceError.ioFailed("Current IconState.plist not found.")
            }
            let currentDesiredRaw = try AppearanceFileIO.readOptional(at: desiredURL)
            let apps = IconLayoutEngine.allAppMultiset(in: baselineDict).values.reduce(0, +)
            let widgets = IconLayoutEngine.widgetCount(in: lists)
            return (currentRaw, currentDesiredRaw, lists.count, apps, widgets)
        }

        return try await commitLayoutData(
            origRaw: origRaw,
            origDesiredRaw: origDesiredRaw,
            targetIconStateRaw: targetRaw,
            targetDesiredRaw: targetDesiredRaw,
            backupDirection: .preRestoreBackup,
            commitDirection: .restoreCommit,
            recordAutoSnapshotLabel: nil,
            note: "Restore original baseline IconState.plist",
            expectedPageCount: pageCount,
            expectedAppCount: appCount,
            expectedWidgetCount: widgetCount,
            deleteDesiredWhenTargetAbsent: true
        )
    }

    // MARK: - Transactional Commit with Backup, Journal, Reread Verification, and Rollback

    private func commitLayoutData(
        origRaw: Data,
        origDesiredRaw: Data?,
        targetIconStateRaw: Data,
        targetDesiredRaw: Data?,
        backupDirection: VersionDirection,
        commitDirection: VersionDirection,
        recordAutoSnapshotLabel: String?,
        note: String,
        expectedPageCount: Int,
        expectedAppCount: Int,
        expectedWidgetCount: Int,
        deleteDesiredWhenTargetAbsent: Bool = false
    ) async throws -> LayoutApplyReceipt {
        let taskID = UUID()

        let origBlob = try await recorder.persistence.blobStore.store(data: origRaw)
        let origDesiredBlob = try await recorder.storeOptionalBlob(origDesiredRaw)
        let targetBlob = try await recorder.persistence.blobStore.store(data: targetIconStateRaw)
        let targetDesiredBlob = try await recorder.storeOptionalBlob(targetDesiredRaw)

        var backupEntries = [
            VersionEntry(
                relativePath: Self.iconStateFileName,
                existed: true,
                blobDigest: origBlob.digest,
                bytes: origBlob.bytes
            )
        ]
        if origDesiredRaw != nil {
            backupEntries.append(
                VersionEntry(
                    relativePath: Self.desiredIconStateFileName,
                    existed: true,
                    blobDigest: origDesiredBlob.digest,
                    bytes: origDesiredBlob.bytes
                )
            )
        } else if deleteDesiredWhenTargetAbsent {
            backupEntries.append(
                VersionEntry(
                    relativePath: Self.desiredIconStateFileName,
                    existed: false,
                    blobDigest: nil,
                    bytes: 0
                )
            )
        }

        let backupVersion = try await recorder.recordVersion(
            assetID: AppearanceAssetIDs.springBoardLayout,
            primaryRelativePath: Self.iconStateFileName,
            direction: backupDirection,
            taskID: taskID,
            entries: backupEntries,
            note: note,
            pinIfFirst: true
        )

        var autoSnapshotID: UUID?

        var journal = try await recorder.createPreparedJournal(
            taskID: taskID,
            assetID: AppearanceAssetIDs.springBoardLayout,
            relativePath: Self.iconStateFileName,
            beforeExisted: true,
            beforeDigest: origBlob.digest,
            beforeBytes: origBlob.bytes,
            afterExisted: true,
            afterDigest: targetBlob.digest,
            afterBytes: targetBlob.bytes,
            backupVersionID: backupVersion.id
        )

        let touched = AppearanceTouchedFlags()
        var syncedDesired = false
        let hook = beforeWriteHook

        do {
            try await recorder.transition(&journal, to: .writing)

            syncedDesired = try await authorizer.withAuthorizedRoot(for: .springBoard) { root -> Bool in
                let iconURL = root.appendingPathComponent(Self.iconStateFileName)
                let desiredURL = root.appendingPathComponent(Self.desiredIconStateFileName)

                try hook?(Self.iconStateFileName)
                touched.mark(Self.iconStateFileName)
                try AppearanceFileIO.writeAtomicVerified(targetIconStateRaw, to: iconURL)

                if let targetDesiredRaw {
                    try hook?(Self.desiredIconStateFileName)
                    touched.mark(Self.desiredIconStateFileName)
                    try AppearanceFileIO.writeAtomicVerified(targetDesiredRaw, to: desiredURL)
                    return true
                }
                if deleteDesiredWhenTargetAbsent, origDesiredRaw != nil {
                    // Baseline had no DesiredIconState; one created since
                    // must not survive a restore-original.
                    touched.mark(Self.desiredIconStateFileName)
                    try AppearanceFileIO.removeIfPresent(at: desiredURL)
                    return true
                }
                return false
            }

            try await recorder.transition(&journal, to: .verifying)

            // Independent reread & SHA-256 verification.
            let verifiedDigest = try await authorizer.withAuthorizedRoot(for: .springBoard) { root -> String in
                let iconURL = root.appendingPathComponent(Self.iconStateFileName)
                guard let reread = try AppearanceFileIO.readOptional(at: iconURL) else {
                    throw AppearanceError.ioFailed("IconState.plist missing during post-write verification.")
                }
                let actual = AppearanceFileIO.sha256Hex(reread)
                guard actual == targetBlob.digest else {
                    throw AppearanceError.ioFailed("IconState.plist SHA-256 mismatch after write.")
                }
                if deleteDesiredWhenTargetAbsent, targetDesiredRaw == nil,
                   origDesiredRaw != nil {
                    let desiredURL = root.appendingPathComponent(Self.desiredIconStateFileName)
                    guard try AppearanceFileIO.readOptional(at: desiredURL) == nil else {
                        throw AppearanceError.ioFailed("DesiredIconState.plist still present after restore-original.")
                    }
                }
                if targetDesiredRaw != nil, let expectedDesired = targetDesiredBlob.digest {
                    let desiredURL = root.appendingPathComponent(Self.desiredIconStateFileName)
                    guard let rereadDesired = try AppearanceFileIO.readOptional(at: desiredURL) else {
                        throw AppearanceError.ioFailed("DesiredIconState.plist missing during verification.")
                    }
                    guard AppearanceFileIO.sha256Hex(rereadDesired) == expectedDesired else {
                        throw AppearanceError.ioFailed("DesiredIconState.plist SHA-256 mismatch after write.")
                    }
                }
                return actual
            }

            // Records/metadata move only after verification, so a
            // failed write never leaves them describing a state that
            // was rolled back.
            // Pin original baseline once on first mutation.
            if (try loadOriginalBaseline()) == nil {
                try saveOriginalBaseline(
                    OriginalBaselineRecord(
                        iconStateBlobDigest: origBlob.digest,
                        desiredIconStateBlobDigest: origDesiredBlob.digest,
                        pinnedVersionID: backupVersion.id,
                        createdAt: Date()
                    )
                )
            }

            if let autoLabel = recordAutoSnapshotLabel {
                let origDict = try AppearanceFileIO.readPlistDictionary(
                    origRaw,
                    at: URL(fileURLWithPath: Self.iconStateFileName)
                )
                let origPages = (origDict["iconLists"] as? [[Any]])?.count ?? 0
                let origApps = IconLayoutEngine.allAppMultiset(in: origDict).values.reduce(0, +)
                let snap = LayoutSnapshot(
                    id: UUID(),
                    name: autoLabel,
                    createdAt: Date(),
                    pageCount: origPages,
                    appCount: origApps,
                    isAuto: true,
                    iconStateBlobDigest: origBlob.digest,
                    desiredIconStateBlobDigest: origDesiredBlob.digest,
                    versionID: backupVersion.id
                )
                try appendAutoSnapshot(snap)
                autoSnapshotID = snap.id
            }


            var commitEntries = [
                VersionEntry(
                    relativePath: Self.iconStateFileName,
                    existed: true,
                    blobDigest: targetBlob.digest,
                    bytes: targetBlob.bytes
                )
            ]
            if syncedDesired {
                commitEntries.append(
                    VersionEntry(
                        relativePath: Self.desiredIconStateFileName,
                        existed: targetDesiredRaw != nil,
                        blobDigest: targetDesiredBlob.digest,
                        bytes: targetDesiredBlob.bytes
                    )
                )
            }

            let committedVersion = try await recorder.recordVersion(
                assetID: AppearanceAssetIDs.springBoardLayout,
                primaryRelativePath: Self.iconStateFileName,
                direction: commitDirection,
                taskID: taskID,
                parentVersionID: backupVersion.id,
                entries: commitEntries,
                note: note
            )
            try await recorder.transition(&journal, to: .completed)

            return LayoutApplyReceipt(
                snapshotID: autoSnapshotID,
                backupVersionID: backupVersion.id,
                committedVersionID: committedVersion.id,
                transactionID: journal.id,
                verifiedIconStateSHA256: verifiedDigest,
                syncedDesiredIconState: syncedDesired,
                pageCount: expectedPageCount,
                appCount: expectedAppCount,
                widgetCount: expectedWidgetCount
            )
        } catch {
            try? await recorder.transition(&journal, to: .rollingBack, errorMessage: error.localizedDescription)
            var rollbackFailedMessage: String?
            if !touched.isEmpty {
                do {
                    try await authorizer.withAuthorizedRoot(for: .springBoard) { root in
                        if touched.contains(Self.iconStateFileName) {
                            let iconURL = root.appendingPathComponent(Self.iconStateFileName)
                            try AppearanceFileIO.writeAtomicVerified(origRaw, to: iconURL)
                        }
                        if touched.contains(Self.desiredIconStateFileName) {
                            let desiredURL = root.appendingPathComponent(Self.desiredIconStateFileName)
                            if let origDesiredRaw {
                                try AppearanceFileIO.writeAtomicVerified(origDesiredRaw, to: desiredURL)
                            } else {
                                try AppearanceFileIO.removeIfPresent(at: desiredURL)
                            }
                        }
                    }
                } catch let rollbackError {
                    rollbackFailedMessage = rollbackError.localizedDescription
                }
            }
            if let rollbackFailedMessage {
                try? await recorder.transition(
                    &journal,
                    to: .failed,
                    needsManualResolution: true,
                    errorMessage: "Rollback failed: \(rollbackFailedMessage)"
                )
            } else {
                try? await recorder.transition(&journal, to: .failed, errorMessage: error.localizedDescription)
            }
            throw error
        }
    }

    // MARK: - Local Metadata Index Helpers

    private func autoBackupLabel(for plan: LayoutPlan) -> String {
        switch plan.action {
        case .group:
            return "Auto Backup · Grouping"
        case .sort:
            return plan.descending ? "Auto Backup · Sort Z -> A" : "Auto Backup · Sort A -> Z"
        case .dissolve:
            return "Auto Backup · Dissolve Folders"
        case .none:
            return "Auto Backup"
        }
    }

    private func loadSnapshotsInternal() throws -> [LayoutSnapshot] {
        guard let data = try AppearanceFileIO.readOptional(at: snapshotsIndexURL) else {
            return []
        }
        return try AppearanceFileIO.makeJSONDecoder()
            .decode([LayoutSnapshot].self, from: data)
            .sorted { $0.createdAt > $1.createdAt }
    }

    private func saveSnapshotsInternal(_ list: [LayoutSnapshot]) throws {
        let data = try AppearanceFileIO.makeJSONEncoder().encode(list)
        try AppearanceFileIO.writeAtomicVerified(data, to: snapshotsIndexURL)
    }

    private func appendAutoSnapshot(_ snapshot: LayoutSnapshot) throws {
        var list = try loadSnapshotsInternal()
        list.insert(snapshot, at: 0)
        var autoSeen = 0
        var kept: [LayoutSnapshot] = []
        for item in list {
            if item.isAuto {
                autoSeen += 1
                if autoSeen <= Self.maxAutoBackups {
                    kept.append(item)
                }
            } else {
                kept.append(item)
            }
        }
        try saveSnapshotsInternal(kept)
    }

    private func loadOriginalBaseline() throws -> OriginalBaselineRecord? {
        guard let data = try AppearanceFileIO.readOptional(at: originalBaselineURL) else {
            return nil
        }
        return try AppearanceFileIO.makeJSONDecoder().decode(OriginalBaselineRecord.self, from: data)
    }

    private func saveOriginalBaseline(_ record: OriginalBaselineRecord) throws {
        let data = try AppearanceFileIO.makeJSONEncoder().encode(record)
        try AppearanceFileIO.writeAtomicVerified(data, to: originalBaselineURL)
    }
}
