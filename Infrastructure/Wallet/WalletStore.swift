// SPDX-License-Identifier: GPL-3.0-only
//
// WalletStore.swift
// Real Apple Wallet card enumeration, artwork reading, pre-write backup,
// per-card transactional replacement, cache invalidation/regeneration handling,
// per-card restoration, card identity mismatch protection, and crash recovery.
//
// Upstream references (GPL-3.0-only):
// - Facet (https://github.com/huami1314/Facet, commit 9880db5aa71475079dbf92211567cc44ece6e1f0):
//   Sources/Core/CardStore.swift
// - GestaltX (https://github.com/huami1314/GestaltX, commit 8f811f943467579aef7e79800cc0151a1a1c2fcc):
//   GestaltX/LaunchArtworkStore.swift, GestaltX/ContainerOriginals.swift

import Foundation

public final class WalletStore: WalletStoreProtocol, Sendable {
    /// Collapses digit runs of 7+ (space/dash separators allowed)
    /// to bullets so pass-derived display text cannot carry a
    /// full card number past the tail-digits guard.
    static func redactLongDigitRuns(_ text: String) -> String {
        // Span = digit groups joined by separators made only of
        // whitespace/dash/x/bullet chars, any length (stage 20:
        // a <=4 cap let "4111     1111 ..." survive). Other
        // letters break the span. Trailing separators are NOT
        // part of the span, so "Card 1234 ... 3456 end" keeps
        // its space (stage 19).
        let characters = Array(text)
        var result = ""
        var index = 0
        while index < characters.count {
            guard characters[index].isNumber else {
                result.append(characters[index])
                index += 1
                continue
            }
            var end = index
            var digits = 0
            while true {
                while end < characters.count, characters[end].isNumber {
                    digits += 1
                    end += 1
                }
                // Look ahead: separator then another digit? Either
                // separator-only chars of any length, or any short
                // (<=4) non-digit run (letter separators, stage 19).
                var probe = end
                while probe < characters.count,
                      characters[probe].isWhitespace
                        || "-–—xX*•·".contains(characters[probe]) {
                    probe += 1
                }
                if !(probe < characters.count && characters[probe].isNumber) {
                    probe = end
                    while probe < characters.count,
                          !characters[probe].isNumber,
                          probe - end < 4 {
                        probe += 1
                    }
                }
                if probe < characters.count,
                   characters[probe].isNumber,
                   probe > end {
                    end = probe
                    continue
                }
                break
            }
            if digits >= 7 {
                result += "\u{2022}\u{2022}\u{2022}\u{2022}"
            } else {
                result += String(characters[index..<end])
            }
            index = end
        }
        return result
    }

    private let rootAccess: any WalletPassesRootAccess
    private let fileAccess: any WalletFileAccessAdapter
    private let codec: any WalletArtworkCodecProtocol
    private let blobStore: any BlobStoreProtocol
    private let versionStore: any VersionStoreProtocol
    private let taskStore: any TaskStoreProtocol
    private let coordinator: TaskCoordinator
    private let backupStore: any WalletBackupStoreProtocol
    private let journalStore: any WalletJournalStoreProtocol
    private let cardStateStore: any WalletCardStateStoreProtocol
    private let rollingBackupLimit: Int

    public init(
        rootAccess: any WalletPassesRootAccess,
        fileAccess: any WalletFileAccessAdapter = LocalWalletFileAccessAdapter(),
        codec: any WalletArtworkCodecProtocol = CoreGraphicsWalletArtworkCodec(),
        blobStore: any BlobStoreProtocol,
        versionStore: any VersionStoreProtocol,
        taskStore: any TaskStoreProtocol,
        coordinator: TaskCoordinator,
        backupStore: any WalletBackupStoreProtocol,
        journalStore: any WalletJournalStoreProtocol,
        cardStateStore: any WalletCardStateStoreProtocol,
        rollingBackupLimit: Int = WalletCacheConstants.defaultRollingBackupLimit
    ) {
        self.rootAccess = rootAccess
        self.fileAccess = fileAccess
        self.codec = codec
        self.blobStore = blobStore
        self.versionStore = versionStore
        self.taskStore = taskStore
        self.coordinator = coordinator
        self.backupStore = backupStore
        self.journalStore = journalStore
        self.cardStateStore = cardStateStore
        self.rollingBackupLimit = rollingBackupLimit
    }

    public convenience init(
        paths: StoragePaths,
        rootAccess: any WalletPassesRootAccess,
        fileAccess: any WalletFileAccessAdapter = LocalWalletFileAccessAdapter(),
        codec: any WalletArtworkCodecProtocol = CoreGraphicsWalletArtworkCodec(),
        blobStore: any BlobStoreProtocol,
        versionStore: any VersionStoreProtocol,
        taskStore: any TaskStoreProtocol,
        coordinator: TaskCoordinator,
        rollingBackupLimit: Int = WalletCacheConstants.defaultRollingBackupLimit
    ) {
        self.init(
            rootAccess: rootAccess,
            fileAccess: fileAccess,
            codec: codec,
            blobStore: blobStore,
            versionStore: versionStore,
            taskStore: taskStore,
            coordinator: coordinator,
            backupStore: JSONWalletBackupStore(paths: paths),
            journalStore: JSONWalletJournalStore(paths: paths),
            cardStateStore: JSONWalletCardStateStore(paths: paths),
            rollingBackupLimit: rollingBackupLimit
        )
    }

    // MARK: - Capability & Enumeration

    public func probeCapability() async -> WalletCapabilityState {
        do {
            let scan = try await scanCards()
            return scan.capability
        } catch let error as WalletError {
            if case .capabilityUnavailable(let reason) = error {
                return .unavailable(reason: reason)
            }
            return .unavailable(reason: .backendUnavailable(detail: error.localizedDescription))
        } catch {
            return .unavailable(reason: .backendUnavailable(detail: error.localizedDescription))
        }
    }

    public func scanCards() async throws -> WalletScanResult {
        try await withRootLease(forWrite: false) { lease in
            let names = try await fileAccess.listDirectoryNames(
                at: lease.cardsRootURL,
                within: lease.cardsRootURL
            )
            let runtimeStates = (try? await cardStateStore.allStates(deviceID: lease.deviceID)) ?? [:]
            let blockedSet = Set((try? await journalStore.blockedJournals())?.map(\.cardIdentity.cardID) ?? [])

            var cards: [WalletCard] = []
            var issues: [WalletScanIssue] = []

            for name in names where name.hasSuffix(".pkpass") {
                try Task.checkCancellation()
                let cardID = String(name.dropLast(".pkpass".count))
                do {
                    try WalletArtworkRules.validateCardID(cardID)
                    let card = try await loadCard(
                        cardID: cardID,
                        lease: lease,
                        runtimeState: runtimeStates[cardID],
                        isBlocked: blockedSet.contains(cardID)
                    )
                    cards.append(card)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    issues.append(WalletScanIssue(cardID: cardID, reason: error.localizedDescription))
                }
            }

            cards.sort { $0.id < $1.id }
            let replaceableCount = cards.filter { $0.replaceability.isReplaceable }.count
            let capability = evaluateCapability(
                lease: lease,
                cardCount: cards.count,
                replaceableCount: replaceableCount,
                issueCount: issues.count
            )

            return WalletScanResult(
                rootOrigin: lease.origin,
                passesRootPath: lease.cardsRootURL.path,
                capability: capability,
                cards: cards,
                issues: issues,
                scannedAt: Date()
            )
        }
    }

    public func readCard(cardID: String) async throws -> WalletCard {
        try WalletArtworkRules.validateCardID(cardID)
        return try await withRootLease(forWrite: false) { lease in
            let state = try? await cardStateStore.state(deviceID: lease.deviceID, cardID: cardID)
            let blocked = (try? await journalStore.blockedJournal(forCardID: cardID)) != nil
            return try await loadCard(
                cardID: cardID,
                lease: lease,
                runtimeState: state,
                isBlocked: blocked
            )
        }
    }

    public func readArtworkData(cardID: String, fileName: String) async throws -> Data {
        try WalletArtworkRules.validateCardID(cardID)
        guard WalletArtworkRules.classify(fileName: fileName) != nil else {
            throw WalletError.disallowedTargetPath(fileName)
        }
        return try await withRootLease(forWrite: false) { lease in
            let url = artworkURL(cardID: cardID, fileName: fileName, cardsRoot: lease.cardsRootURL)
            guard let data = try await fileAccess.readRegularFile(
                at: url, within: lease.cardsRootURL, maxBytes: 32 * 1024 * 1024
            ) else {
                throw WalletError.cardNotFound(cardID: "\(cardID)/\(fileName)")
            }
            return data
        }
    }

    public func readPrimaryArtworkThumbnails(
        for cards: [WalletCard],
        maxDimension: Int
    ) async -> WalletThumbnailBatch {
        let targets: [(card: WalletCard, resource: WalletArtworkResource)] = cards.compactMap { card in
            guard let fileName = card.primaryArtworkFileName,
                  let resource = card.artworkResources.first(where: { $0.fileName == fileName }),
                  resource.bytes > 0, resource.bytes <= 32 * 1024 * 1024
            else { return nil }
            return (card, resource)
        }
        guard !targets.isEmpty, maxDimension > 0 else { return WalletThumbnailBatch() }
        do {
            let thumbnails = try await withRootLease(forWrite: false) { lease in
                var thumbnails: [String: Data] = [:]
                // Aggregate budget: per-file caps alone let a huge
                // pass collection hold the lease (and the list)
                // unboundedly; cards past the budget keep honest
                // placeholders (stage 13).
                var budget = 256 * 1024 * 1024
                var outputBytes = 0
                for target in targets.prefix(256) {
                    if Task.isCancelled { break }
                    guard target.resource.bytes <= budget else { continue }
                    let url = artworkURL(
                        cardID: target.card.id,
                        fileName: target.resource.fileName,
                        cardsRoot: lease.cardsRootURL
                    )
                    guard let data = try? await fileAccess.readRegularFile(
                        at: url, within: lease.cardsRootURL,
                        maxBytes: 32 * 1024 * 1024
                    ),
                    // A face that changed since the scan is not shown
                    // half-read; rescan picks up the new digest.
                    TextDiffEngine.sha256Hex(data) == target.resource.sha256,
                    let thumbnail = codec.renderThumbnail(
                        artworkData: data,
                        format: target.resource.format,
                        maxDimension: maxDimension
                    )
                    else { continue }
                    // Charge actual bytes read + retained output
                    // (stage 19), not just the scan-time size.
                    budget -= data.count
                    outputBytes += thumbnail.count
                    guard outputBytes <= 64 * 1024 * 1024 else { break }
                    thumbnails[target.card.id] = thumbnail
                }
                return thumbnails
            }
            return WalletThumbnailBatch(thumbnails: thumbnails)
        } catch {
            // Whole-batch failure is reported, not swallowed into
            // placeholders indistinguishable from missing artwork.
            NSLog("wallet thumbnail batch failed")
            return WalletThumbnailBatch(failureMessage: error.localizedDescription)
        }
    }

    // MARK: - Cache Regeneration Inspection

    public func inspectCacheRegeneration(for card: WalletCard) async throws -> WalletCacheInspection {
        try WalletArtworkRules.validateCardID(card.id)
        return try await withRootLease(forWrite: false) { lease in
            let live = try await loadCard(
                cardID: card.id,
                lease: lease,
                runtimeState: try? await cardStateStore.state(deviceID: lease.deviceID, cardID: card.id),
                isBlocked: (try? await journalStore.blockedJournal(forCardID: card.id)) != nil
            )
            try verifyIdentityMatch(expected: card.identity, actual: live.identity)

            var state = try await cardStateStore.state(deviceID: lease.deviceID, cardID: card.id)
            var regenerated: [WalletCacheResource] = []
            var invalidated: [WalletCacheResource] = []
            var absent: [WalletCacheResource] = []

            for cache in live.cacheResources {
                if !cache.directoryExisted || !cache.fileExisted {
                    absent.append(cache)
                } else if cache.isInvalidationMarker {
                    invalidated.append(cache)
                } else if isSystemRegenerated(cache: cache, runtimeState: state, targetEntry: nil) {
                    regenerated.append(cache)
                }
            }

            let now = Date()
            let refreshState: WalletDisplayRefreshState
            if live.isBlockedForRecovery {
                refreshState = .blockedForRecovery
            } else if !regenerated.isEmpty {
                refreshState = .cacheRegenerated
                if var existingState = state {
                    existingState.cacheRegeneratedAt = existingState.cacheRegeneratedAt ?? now
                    existingState.displayRefreshState = .cacheRegenerated
                    try await cardStateStore.save(existingState)
                    state = existingState
                }
            } else if let existingState = state {
                refreshState = existingState.displayRefreshState
            } else {
                refreshState = .original
            }

            return WalletCacheInspection(
                cardID: card.id,
                inspectedAt: now,
                displayRefreshState: refreshState,
                regeneratedEntries: regenerated,
                invalidatedEntries: invalidated,
                absentEntries: absent
            )
        }
    }

    // MARK: - Single-Card Transactional Replacement

    public func replaceCardArtwork(_ request: WalletReplaceRequest) async throws -> WalletApplyReceipt {
        try await executeReplace(request, parentTaskID: nil)
    }

    public func replaceCardsBatch(
        _ requests: [WalletReplaceRequest],
        stopOnFailure: Bool = true
    ) async throws -> WalletBatchReplaceReport {
        let parentTaskID = UUID()
        var results: [WalletBatchReplaceItemResult] = []
        var stoppedEarly = false

        for (index, request) in requests.enumerated() {
            do {
                let receipt = try await executeReplace(request, parentTaskID: parentTaskID)
                results.append(.succeeded(receipt))
            } catch {
                results.append(.failed(cardID: request.expectedCard.id, errorDescription: error.localizedDescription))
                if stopOnFailure {
                    stoppedEarly = true
                    for remaining in requests.dropFirst(index + 1) {
                        results.append(
                            .skipped(
                                cardID: remaining.expectedCard.id,
                                reason: "Paused after failure on card \(request.expectedCard.id)."
                            )
                        )
                    }
                    break
                }
            }
        }

        return WalletBatchReplaceReport(
            parentTaskID: parentTaskID,
            results: results,
            stoppedEarlyOnFailure: stoppedEarly
        )
    }

    // MARK: - Backups & Per-Card Restoration

    public func backups(forCardID cardID: String) async throws -> [WalletBackupManifest] {
        try WalletArtworkRules.validateCardID(cardID)
        return try await backupStore.manifests(forCardID: cardID)
    }

    public func originalBackup(forCardID cardID: String) async throws -> WalletBackupManifest? {
        try WalletArtworkRules.validateCardID(cardID)
        return try await backupStore.originalManifest(forCardID: cardID)
    }

    public func restoreOriginalCard(
        expectedCard: WalletCard,
        cacheConflictPolicy: WalletCacheConflictPolicy = .requireReviewOnRegeneratedCache,
        idempotencyKey: String = UUID().uuidString
    ) async throws -> WalletRestoreReceipt {
        guard let original = try await originalBackup(forCardID: expectedCard.id) else {
            throw WalletError.backupManifestNotFound(cardID: expectedCard.id, versionID: UUID())
        }
        return try await restoreCard(
            WalletRestoreRequest(
                idempotencyKey: idempotencyKey,
                expectedCard: expectedCard,
                targetVersionID: original.versionID,
                cacheConflictPolicy: cacheConflictPolicy,
                note: "Restore original card artwork"
            )
        )
    }

    public func restoreCard(_ request: WalletRestoreRequest) async throws -> WalletRestoreReceipt {
        let cardID = request.expectedCard.id
        try WalletArtworkRules.validateCardID(cardID)

        let planHash = TextDiffEngine.sha256Hex(
            "wallet-restore|\(request.expectedCard.identity.stableInstanceID)|\(request.targetVersionID.uuidString)|\(request.cacheConflictPolicy.rawValue)"
        )
        let stepNames = [
            "Verify card identity & backup manifest",
            "Check cache regeneration state",
            "Backup current card state",
            "Prepare journal",
            "Restore artwork & cache files",
            "Independent reread & digest check",
            "Commit restored version"
        ]

        return try await coordinator.runTask(
            idempotencyKey: request.idempotencyKey,
            kind: .restoreVersion,
            assetID: request.expectedCard.asset.id,
            title: "Restore \(request.expectedCard.displayName)",
            planHash: planHash,
            stepNames: stepNames,
            existingResultResolver: { [self] completedTask in
                try await self.reconstructRestoreReceipt(from: completedTask)
            },
            operation: { [self] taskID, reportStep, bindTransaction in
                let receipt = try await self.performRestoreTransaction(
                    taskID: taskID,
                    request: request,
                    reportStep: reportStep,
                    bindTransaction: bindTransaction
                )
                return (receipt, receipt.committedVersionID)
            }
        )
    }

    // MARK: - Interrupted Transaction Recovery

    public func scanAndRecoverInterruptedTransactions() async throws -> WalletRecoveryReport {
        let incomplete = try await journalStore.incompleteJournals()
        var autoCompleted: [UUID] = []
        var autoRolledBack: [UUID] = []
        var blocked: [WalletTransactionJournal] = []

        for existing in incomplete {
            if existing.needsManualResolution {
                blocked.append(existing)
                continue
            }

            let outcome = try await coordinator.withAssetLock(for: existing.assetID) { [self] in
                try await self.recoverSingleJournal(existing)
            }
            switch outcome {
            case .completed(let updated):
                autoCompleted.append(updated.id)
            case .rolledBack(let updated):
                autoRolledBack.append(updated.id)
            case .blocked(let updated):
                blocked.append(updated)
            }
        }

        let allBlocked = try await journalStore.blockedJournals()
        var seen = Set(blocked.map(\.id))
        for item in allBlocked where !seen.contains(item.id) {
            seen.insert(item.id)
            blocked.append(item)
        }

        return WalletRecoveryReport(
            scannedCount: incomplete.count,
            autoCompletedIDs: autoCompleted,
            autoRolledBackIDs: autoRolledBack,
            blockedForManualResolution: blocked
        )
    }

    public func resolveBlockedTransaction(
        transactionID: UUID,
        choice: ManualRecoveryChoice
    ) async throws -> WalletTransactionJournal {
        guard let initial = try await journalStore.journal(id: transactionID) else {
            throw WalletError.transactionNotFound(transactionID)
        }
        guard initial.needsManualResolution else {
            throw WalletError.transactionNotBlocked(transactionID)
        }

        return try await coordinator.withAssetLock(for: initial.assetID) { [self] in
            // Re-read inside the lock: a concurrent resolve that
            // finished first must not be re-executed on the stale
            // pre-lock snapshot (stage 11).
            guard let fresh = try await self.journalStore.journal(id: transactionID) else {
                throw WalletError.transactionNotFound(transactionID)
            }
            guard fresh.needsManualResolution else {
                throw WalletError.transactionNotBlocked(transactionID)
            }
            return try await self.withRootLease(forWrite: true) { lease in
                var journal = fresh
                let cardID = journal.cardIdentity.cardID
                let liveCard = try await self.loadCard(
                    cardID: cardID,
                    lease: lease,
                    runtimeState: try? await self.cardStateStore.state(deviceID: lease.deviceID, cardID: cardID),
                    isBlocked: true
                )

                switch choice {
                case .keepExternal:
                    let snapshotManifest = try await self.captureLiveBackupManifest(
                        card: liveCard,
                        lease: lease,
                        taskID: journal.taskID,
                        direction: .manualResolution,
                        pinnedOriginal: false,
                        note: "Manual resolution: kept external card state"
                    )
                    journal.needsManualResolution = false
                    journal.phase = .failed
                    journal.subStage = .finalized
                    journal.errorMessage = "Resolved manually: kept external Wallet card state."
                    journal.updatedAt = Date()
                    try await self.journalStore.save(journal)
                    try await self.updateCardRuntimeState(
                        card: liveCard,
                        committedVersionID: snapshotManifest.versionID,
                        appliedAt: Date(),
                        invalidatedCaches: false,
                        displayRefreshState: .cacheRegenerated,
                        expectedCacheDigests: self.liveCacheDigestMap(for: liveCard)
                    )
                    await self.updateLinkedTask(
                        taskID: journal.taskID,
                        state: .failed,
                        resultVersionID: snapshotManifest.versionID,
                        errorSummary: journal.errorMessage
                    )
                    return journal

                case .forceRestoreBackup:
                    try self.verifyIdentityMatch(expected: journal.cardIdentity, actual: liveCard.identity)

                    guard let backupManifest = try await self.backupStore.manifest(
                        cardID: cardID,
                        versionID: journal.backupVersionID
                    ) else {
                        throw WalletError.backupManifestNotFound(cardID: cardID, versionID: journal.backupVersionID)
                    }
                    let validatedPayloads = try await self.validateManifestAndLoadPayloads(
                        manifest: backupManifest,
                        expectedIdentity: liveCard.identity
                    )

                    // Preserve external state before forcing rollback.
                    let externalBackup = try await self.captureLiveBackupManifest(
                        card: liveCard,
                        lease: lease,
                        taskID: journal.taskID,
                        direction: .preRestoreBackup,
                        pinnedOriginal: false,
                        note: "External state backed up before forced recovery restore"
                    )

                    for entry in backupManifest.entries {
                        try await self.applyManifestEntry(
                            entry: entry,
                            payload: validatedPayloads[self.entryKey(entry.kind, entry.target)],
                            cardID: cardID,
                            lease: lease
                        )
                    }

                    // Independent reread verification after forced restore.
                    for entry in backupManifest.entries {
                        try await self.verifyManifestEntryOnDisk(
                            entry: entry,
                            cardID: cardID,
                            lease: lease
                        )
                    }

                    let postCard = try await self.loadCard(
                        cardID: cardID,
                        lease: lease,
                        runtimeState: nil,
                        isBlocked: false
                    )
                    let restoredManifest = try await self.captureLiveBackupManifest(
                        card: postCard,
                        lease: lease,
                        taskID: journal.taskID,
                        parentVersionID: externalBackup.versionID,
                        direction: .restoreCommit,
                        pinnedOriginal: false,
                        note: "Forced restore from pre-transaction backup"
                    )

                    journal.needsManualResolution = false
                    journal.phase = .failed
                    journal.subStage = .finalized
                    journal.errorMessage = "Resolved manually: restored pre-transaction backup."
                    journal.updatedAt = Date()
                    try await self.journalStore.save(journal)
                    try await self.updateCardRuntimeState(
                        card: postCard,
                        committedVersionID: restoredManifest.versionID,
                        appliedAt: nil,
                        invalidatedCaches: false,
                        displayRefreshState: .restoredAwaitingWalletReopen,
                        expectedCacheDigests: self.liveCacheDigestMap(for: postCard)
                    )
                    await self.updateLinkedTask(
                        taskID: journal.taskID,
                        state: .failed,
                        resultVersionID: restoredManifest.versionID,
                        errorSummary: journal.errorMessage
                    )
                    return journal
                }
            }
        }
    }

    // MARK: - Replace Transaction Core

    private func executeReplace(
        _ request: WalletReplaceRequest,
        parentTaskID: UUID?
    ) async throws -> WalletApplyReceipt {
        let cardID = request.expectedCard.id
        try WalletArtworkRules.validateCardID(cardID)
        _ = try codec.validateSourceImage(request.sourceImageData)

        let sourceDigest = TextDiffEngine.sha256Hex(request.sourceImageData)
        let planHash = TextDiffEngine.sha256Hex(
            "wallet-replace|\(request.expectedCard.identity.stableInstanceID)|\(request.expectedCard.baselineCompositeDigest)|\(sourceDigest)"
        )
        let stepNames = [
            "Verify card identity & baseline",
            "Render scale-matched PNG/PDF artwork",
            "Backup original artwork & caches",
            "Prepare journal",
            "Replace artwork & invalidate caches",
            "Independent reread & dimension verify",
            "Commit version & prune rolling backups"
        ]

        return try await coordinator.runTask(
            idempotencyKey: request.idempotencyKey,
            kind: .safeWrite,
            assetID: request.expectedCard.asset.id,
            title: "Replace \(request.expectedCard.displayName)",
            planHash: planHash,
            stepNames: stepNames,
            existingResultResolver: { [self] completedTask in
                try await self.reconstructApplyReceipt(from: completedTask)
            },
            operation: { [self] taskID, reportStep, bindTransaction in
                let receipt = try await self.performReplaceTransaction(
                    taskID: taskID,
                    parentTaskID: parentTaskID,
                    request: request,
                    reportStep: reportStep,
                    bindTransaction: bindTransaction
                )
                return (receipt, receipt.committedVersionID)
            }
        )
    }

    private func performReplaceTransaction(
        taskID: UUID,
        parentTaskID: UUID?,
        request: WalletReplaceRequest,
        reportStep: @escaping @Sendable (TaskStepUpdate) async -> Void,
        bindTransaction: @escaping @Sendable (UUID) async -> Void
    ) async throws -> WalletApplyReceipt {
        let cardID = request.expectedCard.id

        return try await withRootLease(forWrite: true) { lease in
            // Step 0: Identity, recovery lock, replaceability, and baseline verification.
            await reportStep(TaskStepUpdate(sequence: 0, status: .running))
            try Task.checkCancellation()

            if let blocked = try await journalStore.blockedJournal(forCardID: cardID) {
                await reportStep(TaskStepUpdate(sequence: 0, status: .failed, detail: "Card locked for recovery"))
                throw WalletError.cardBlockedForRecovery(cardID: cardID, transactionID: blocked.id)
            }
            if let incomplete = try await journalStore.incompleteJournals().first(where: { $0.cardIdentity.cardID == cardID }) {
                await reportStep(TaskStepUpdate(sequence: 0, status: .failed, detail: "Incomplete transaction exists"))
                throw WalletError.cardBlockedForRecovery(cardID: cardID, transactionID: incomplete.id)
            }

            let liveCard = try await loadCard(
                cardID: cardID,
                lease: lease,
                runtimeState: try? await cardStateStore.state(deviceID: lease.deviceID, cardID: cardID),
                isBlocked: false
            )
            try verifyIdentityMatch(expected: request.expectedCard.identity, actual: liveCard.identity)

            guard liveCard.replaceability.isReplaceable, !liveCard.artworkResources.isEmpty else {
                let isRealtime: Bool
                if case .realtimeMetalOnly = liveCard.replaceability {
                    isRealtime = true
                } else {
                    isRealtime = false
                }
                throw WalletError.noReplaceableArtwork(cardID: cardID, isRealtimeMetal: isRealtime)
            }

            if request.enforceBaselineMatch && liveCard.baselineCompositeDigest != request.expectedCard.baselineCompositeDigest {
                throw WalletError.baselineMismatch(
                    cardID: cardID,
                    expectedDigest: request.expectedCard.baselineCompositeDigest,
                    actualDigest: liveCard.baselineCompositeDigest
                )
            }
            await reportStep(
                TaskStepUpdate(sequence: 0, status: .completed, beforeHash: liveCard.baselineCompositeDigest)
            )

            // Step 1: Render and pre-verify replacement files matching every existing artwork's format & size.
            await reportStep(TaskStepUpdate(sequence: 1, status: .running))
            try Task.checkCancellation()

            struct PlannedArtwork {
                let resource: WalletArtworkResource
                let targetSize: WalletPixelSize
                let data: Data
                let sha256: String
            }

            var plannedArtworks: [PlannedArtwork] = []
            for resource in liveCard.artworkResources.sorted(by: { $0.fileName < $1.fileName }) {
                let targetSize = resource.targetRenderSize
                let rendered = try codec.renderReplacement(
                    sourceImageData: request.sourceImageData,
                    format: resource.format,
                    targetSize: targetSize
                )
                let decodedSize = try codec.inspectDimensions(data: rendered, format: resource.format)
                guard decodedSize == targetSize else {
                    throw WalletError.artworkRenderFailed(
                        fileName: resource.fileName,
                        reason: "Rendered dimensions \(decodedSize.width)x\(decodedSize.height) != expected \(targetSize.width)x\(targetSize.height)."
                    )
                }
                let blob = try await blobStore.store(data: rendered)
                plannedArtworks.append(
                    PlannedArtwork(
                        resource: resource,
                        targetSize: targetSize,
                        data: rendered,
                        sha256: blob.digest
                    )
                )
            }
            await reportStep(TaskStepUpdate(sequence: 1, status: .completed))

            // Step 2: Back up all original artwork & cache state before writing a single byte.
            await reportStep(TaskStepUpdate(sequence: 2, status: .running))
            try Task.checkCancellation()

            let existingOriginal = try await backupStore.originalManifest(forCardID: cardID)
            let isFirstOriginal = existingOriginal == nil || !(existingOriginal?.cardIdentity.matchesCoreIdentity(liveCard.identity) ?? false)
            let backupManifest = try await captureLiveBackupManifest(
                card: liveCard,
                lease: lease,
                taskID: taskID,
                direction: .preWriteBackup,
                pinnedOriginal: isFirstOriginal,
                note: request.note
            )
            _ = try await blobStore.store(data: WalletCacheConstants.invalidationMarkerData)
            await reportStep(
                TaskStepUpdate(sequence: 2, status: .completed, beforeHash: backupManifest.baseDigest)
            )

            // Step 3: Build & persist durable multi-file transaction journal (.prepared).
            await reportStep(TaskStepUpdate(sequence: 3, status: .running))
            try Task.checkCancellation()

            var journalEntries: [WalletJournalEntryState] = []
            for planned in plannedArtworks {
                journalEntries.append(
                    WalletJournalEntryState(
                        kind: .artwork,
                        target: planned.resource.fileName,
                        beforeDirectoryExisted: true,
                        beforeExisted: true,
                        beforeSHA256: planned.resource.sha256,
                        beforeBytes: planned.resource.bytes,
                        beforePermissions: planned.resource.posixPermissions,
                        afterExisted: true,
                        afterSHA256: planned.sha256,
                        afterBytes: Int64(planned.data.count),
                        expectedDimensions: planned.targetSize
                    )
                )
            }

            var missingCacheTargets: [WalletCacheTarget] = []
            var cacheTargetsToInvalidate: [WalletCacheResource] = []
            for cache in liveCard.cacheResources {
                if cache.directoryExisted {
                    cacheTargetsToInvalidate.append(cache)
                    journalEntries.append(
                        WalletJournalEntryState(
                            kind: .cache,
                            target: cache.target.canonicalKey,
                            beforeDirectoryExisted: true,
                            beforeExisted: cache.fileExisted,
                            beforeSHA256: cache.sha256,
                            beforeBytes: cache.bytes,
                            beforePermissions: cache.posixPermissions,
                            afterExisted: true,
                            afterSHA256: WalletCacheConstants.invalidationMarkerSHA256,
                            afterBytes: Int64(WalletCacheConstants.invalidationMarkerData.count),
                            expectedDimensions: nil
                        )
                    )
                } else {
                    missingCacheTargets.append(cache.target)
                }
            }

            var journal = WalletTransactionJournal(
                taskID: taskID,
                parentTaskID: parentTaskID,
                operationKind: .replaceArtwork,
                assetID: liveCard.asset.id,
                cardIdentity: liveCard.identity,
                phase: .prepared,
                subStage: .backupPublished,
                backupVersionID: backupManifest.versionID,
                isRealDevicePassesRoot: lease.origin.isRealDevicePassesRoot,
                entries: journalEntries
            )
            try await journalStore.save(journal)
            await bindTransaction(journal.id)
            await reportStep(TaskStepUpdate(sequence: 3, status: .completed))

            var enteredMutationPhase = false
            do {
                // Step 4: Write artwork files, then invalidate existing cache directories.
                await reportStep(TaskStepUpdate(sequence: 4, status: .running))
                try Task.checkCancellation()

                journal.phase = .writing
                journal.subStage = .writingArtwork
                journal.updatedAt = Date()
                try await journalStore.save(journal)
                enteredMutationPhase = true

                for planned in plannedArtworks {
                    let targetURL = artworkURL(
                        cardID: cardID,
                        fileName: planned.resource.fileName,
                        cardsRoot: lease.cardsRootURL
                    )
                    // Intent-first: in-place writes can tear if the
                    // process dies mid-file; the journal must name
                    // the target before mutation so recovery rolls
                    // it back from backup instead of blocking.
                    journal.writtenTargets.append(entryKey(.artwork, planned.resource.fileName))
                    journal.updatedAt = Date()
                    try await journalStore.save(journal)
                    try await fileAccess.writeRegularFileAtomically(
                        data: planned.data,
                        to: targetURL,
                        within: lease.cardsRootURL,
                        permissions: planned.resource.posixPermissions
                    )
                    journal.updatedAt = Date()
                    try await journalStore.save(journal)
                }

                journal.subStage = .invalidatingCache
                journal.updatedAt = Date()
                try await journalStore.save(journal)

                for cache in cacheTargetsToInvalidate {
                    let targetURL = cacheLeafURL(
                        cardID: cardID,
                        target: cache.target,
                        cardsRoot: lease.cardsRootURL
                    )
                    journal.writtenTargets.append(entryKey(.cache, cache.target.canonicalKey))
                    journal.updatedAt = Date()
                    try await journalStore.save(journal)
                    try await fileAccess.writeRegularFileAtomically(
                        data: WalletCacheConstants.invalidationMarkerData,
                        to: targetURL,
                        within: lease.cardsRootURL,
                        permissions: cache.posixPermissions
                    )
                    journal.updatedAt = Date()
                    try await journalStore.save(journal)
                }
                await reportStep(TaskStepUpdate(sequence: 4, status: .completed))

                // Step 5: Independent uncached reread, SHA-256, decoded dimension, and pass.json integrity check.
                await reportStep(TaskStepUpdate(sequence: 5, status: .running))
                journal.phase = .verifying
                journal.subStage = .verifyingReread
                journal.updatedAt = Date()
                try await journalStore.save(journal)
                try Task.checkCancellation()

                var verifiedArtworks: [WalletVerifiedFileResult] = []
                for planned in plannedArtworks {
                    let targetURL = artworkURL(
                        cardID: cardID,
                        fileName: planned.resource.fileName,
                        cardsRoot: lease.cardsRootURL
                    )
                    guard let reread = try await fileAccess.rereadRegularFileUncached(
                        at: targetURL,
                        within: lease.cardsRootURL
                    ) else {
                        throw WalletError.rereadVerificationFailed(
                            target: planned.resource.fileName,
                            reason: "Written artwork file missing on independent reread."
                        )
                    }
                    let actualDigest = TextDiffEngine.sha256Hex(reread)
                    guard actualDigest == planned.sha256, reread.count == planned.data.count else {
                        throw WalletError.rereadVerificationFailed(
                            target: planned.resource.fileName,
                            reason: "SHA-256 mismatch (expected \(planned.sha256.prefix(12)), actual \(actualDigest.prefix(12)))."
                        )
                    }
                    let actualDimensions = try codec.inspectDimensions(data: reread, format: planned.resource.format)
                    guard actualDimensions == planned.targetSize else {
                        throw WalletError.rereadVerificationFailed(
                            target: planned.resource.fileName,
                            reason: "Decoded dimensions \(actualDimensions.width)x\(actualDimensions.height) != \(planned.targetSize.width)x\(planned.targetSize.height)."
                        )
                    }
                    verifiedArtworks.append(
                        WalletVerifiedFileResult(
                            kind: .artwork,
                            target: planned.resource.fileName,
                            existed: true,
                            sha256: actualDigest,
                            bytes: Int64(reread.count),
                            verifiedDimensions: actualDimensions
                        )
                    )
                }

                var verifiedCaches: [WalletVerifiedFileResult] = []
                for cache in cacheTargetsToInvalidate {
                    let targetURL = cacheLeafURL(
                        cardID: cardID,
                        target: cache.target,
                        cardsRoot: lease.cardsRootURL
                    )
                    guard let reread = try await fileAccess.rereadRegularFileUncached(
                        at: targetURL,
                        within: lease.cardsRootURL
                    ) else {
                        throw WalletError.rereadVerificationFailed(
                            target: cache.target.canonicalKey,
                            reason: "Invalidated cache file missing on independent reread."
                        )
                    }
                    let actualDigest = TextDiffEngine.sha256Hex(reread)
                    guard actualDigest == WalletCacheConstants.invalidationMarkerSHA256 else {
                        throw WalletError.rereadVerificationFailed(
                            target: cache.target.canonicalKey,
                            reason: "Cache invalidation marker mismatch."
                        )
                    }
                    verifiedCaches.append(
                        WalletVerifiedFileResult(
                            kind: .cache,
                            target: cache.target.canonicalKey,
                            existed: true,
                            sha256: actualDigest,
                            bytes: Int64(reread.count),
                            verifiedDimensions: nil
                        )
                    )
                }

                // Confirm pass.json and manifest.json remained untouched.
                let postCard = try await loadCard(
                    cardID: cardID,
                    lease: lease,
                    runtimeState: nil,
                    isBlocked: false
                )
                try verifyIdentityMatch(expected: liveCard.identity, actual: postCard.identity)

                let primaryDigest = postCard.primaryArtworkDigest
                    ?? verifiedArtworks.first?.sha256
                    ?? liveCard.baselineCompositeDigest
                await reportStep(
                    TaskStepUpdate(
                        sequence: 5,
                        status: .completed,
                        beforeHash: liveCard.baselineCompositeDigest,
                        afterHash: primaryDigest
                    )
                )

                // Step 6: Commit version, update card state, prune rolling backups, finalize journal.
                await reportStep(TaskStepUpdate(sequence: 6, status: .running))
                let committedManifest = try await captureLiveBackupManifest(
                    card: postCard,
                    lease: lease,
                    taskID: taskID,
                    parentVersionID: backupManifest.versionID,
                    direction: .postWriteCommit,
                    pinnedOriginal: false,
                    note: request.note
                )

                let now = Date()
                var expectedCaches: [String: String?] = [:]
                for cache in postCard.cacheResources where cache.directoryExisted {
                    expectedCaches[cache.target.canonicalKey] = cache.sha256
                }
                try await updateCardRuntimeState(
                    card: postCard,
                    committedVersionID: committedManifest.versionID,
                    appliedAt: now,
                    invalidatedCaches: !verifiedCaches.isEmpty,
                    displayRefreshState: .writtenAwaitingWalletReopen,
                    expectedCacheDigests: expectedCaches
                )

                journal.phase = .completed
                journal.subStage = .finalized
                journal.updatedAt = now
                try await journalStore.save(journal)

                let protectedIDs = try await journalStore.protectedBackupVersionIDs(forCardID: cardID)
                try await backupStore.pruneRollingBackups(
                    forCardID: cardID,
                    keepRolling: rollingBackupLimit,
                    protectedVersionIDs: protectedIDs
                )
                await reportStep(TaskStepUpdate(sequence: 6, status: .completed, afterHash: primaryDigest))

                return WalletApplyReceipt(
                    taskID: taskID,
                    transactionID: journal.id,
                    cardID: cardID,
                    cardIdentity: postCard.identity,
                    backupVersionID: backupManifest.versionID,
                    committedVersionID: committedManifest.versionID,
                    writtenArtworkFiles: verifiedArtworks,
                    invalidatedCacheFiles: verifiedCaches,
                    missingCacheTargets: missingCacheTargets,
                    primaryArtworkDigest: primaryDigest,
                    isRealDevicePassesRoot: lease.origin.isRealDevicePassesRoot,
                    displayRefreshState: .writtenAwaitingWalletReopen
                )
            } catch {
                try await handleMutationFailure(
                    error: error,
                    enteredMutationPhase: enteredMutationPhase,
                    journal: &journal,
                    lease: lease,
                    reportStep: reportStep
                )
                throw error
            }
        }
    }

    // MARK: - Restore Transaction Core

    private func performRestoreTransaction(
        taskID: UUID,
        request: WalletRestoreRequest,
        reportStep: @escaping @Sendable (TaskStepUpdate) async -> Void,
        bindTransaction: @escaping @Sendable (UUID) async -> Void
    ) async throws -> WalletRestoreReceipt {
        let cardID = request.expectedCard.id

        return try await withRootLease(forWrite: true) { lease in
            // Step 0: Verify lock, card identity, manifest whitelist, and backup blob integrity.
            await reportStep(TaskStepUpdate(sequence: 0, status: .running))
            try Task.checkCancellation()

            if let blocked = try await journalStore.blockedJournal(forCardID: cardID) {
                throw WalletError.cardBlockedForRecovery(cardID: cardID, transactionID: blocked.id)
            }
            if let incomplete = try await journalStore.incompleteJournals().first(where: { $0.cardIdentity.cardID == cardID }) {
                throw WalletError.cardBlockedForRecovery(cardID: cardID, transactionID: incomplete.id)
            }

            guard let targetManifest = try await backupStore.manifest(
                cardID: cardID,
                versionID: request.targetVersionID
            ) else {
                throw WalletError.backupManifestNotFound(cardID: cardID, versionID: request.targetVersionID)
            }

            // Strict card mismatch check between caller expectation, backup manifest, and live pass bundle.
            try verifyIdentityMatch(expected: request.expectedCard.identity, actual: targetManifest.cardIdentity)

            let runtimeState = try? await cardStateStore.state(deviceID: lease.deviceID, cardID: cardID)
            let liveCard = try await loadCard(
                cardID: cardID,
                lease: lease,
                runtimeState: runtimeState,
                isBlocked: false
            )
            try verifyIdentityMatch(expected: targetManifest.cardIdentity, actual: liveCard.identity)

            let validatedPayloads = try await validateManifestAndLoadPayloads(
                manifest: targetManifest,
                expectedIdentity: liveCard.identity
            )
            await reportStep(TaskStepUpdate(sequence: 0, status: .completed, beforeHash: liveCard.baselineCompositeDigest))

            // Step 1: Detect system-regenerated caches and enforce cacheConflictPolicy.
            await reportStep(TaskStepUpdate(sequence: 1, status: .running))
            try Task.checkCancellation()

            let targetCacheByKey = Dictionary(
                uniqueKeysWithValues: targetManifest.cacheEntries.map { ($0.target, $0) }
            )
            var regeneratedCaches: [WalletCacheResource] = []
            for liveCache in liveCard.cacheResources {
                let targetEntry = targetCacheByKey[liveCache.target.canonicalKey]
                if isSystemRegenerated(cache: liveCache, runtimeState: runtimeState, targetEntry: targetEntry) {
                    regeneratedCaches.append(liveCache)
                }
            }

            if !regeneratedCaches.isEmpty && request.cacheConflictPolicy == .requireReviewOnRegeneratedCache {
                await reportStep(
                    TaskStepUpdate(
                        sequence: 1,
                        status: .failed,
                        detail: "Detected \(regeneratedCaches.count) system-regenerated cache file(s)"
                    )
                )
                throw WalletError.regeneratedCacheRequiresReview(cardID: cardID, entries: regeneratedCaches)
            }
            await reportStep(TaskStepUpdate(sequence: 1, status: .completed))

            // Step 2: Back up current card state (including any regenerated caches) before restore.
            await reportStep(TaskStepUpdate(sequence: 2, status: .running))
            try Task.checkCancellation()

            let preRestoreBackup = try await captureLiveBackupManifest(
                card: liveCard,
                lease: lease,
                taskID: taskID,
                direction: .preRestoreBackup,
                pinnedOriginal: false,
                note: request.note ?? "Pre-restore snapshot before restoring \(targetManifest.versionID.uuidString.prefix(8))"
            )
            if request.cacheConflictPolicy == .backupAndInvalidateCache {
                _ = try await blobStore.store(data: WalletCacheConstants.invalidationMarkerData)
            }
            await reportStep(TaskStepUpdate(sequence: 2, status: .completed, beforeHash: preRestoreBackup.baseDigest))

            // Step 3: Build restore plan & persist durable journal (.prepared).
            await reportStep(TaskStepUpdate(sequence: 3, status: .running))
            try Task.checkCancellation()

            let liveArtworkByName = Dictionary(
                uniqueKeysWithValues: liveCard.artworkResources.map { ($0.fileName, $0) }
            )
            let liveCacheByKey = Dictionary(
                uniqueKeysWithValues: liveCard.cacheResources.map { ($0.target.canonicalKey, $0) }
            )

            struct PlannedRestoreAction {
                let entry: WalletJournalEntryState
                let payload: Data?
                let targetPermissions: UInt16?
                let format: WalletArtworkFormat?
            }

            var artworkActions: [PlannedRestoreAction] = []
            for targetEntry in targetManifest.artworkEntries.sorted(by: { $0.target < $1.target }) {
                guard let descriptor = WalletArtworkRules.classify(fileName: targetEntry.target) else {
                    throw WalletError.disallowedTargetPath(targetEntry.target)
                }
                let live = liveArtworkByName[targetEntry.target]
                let payload = targetEntry.existed ? validatedPayloads[entryKey(.artwork, targetEntry.target)] : nil
                let expectedDims: WalletPixelSize?
                if let payload {
                    expectedDims = try codec.inspectDimensions(data: payload, format: descriptor.format)
                } else {
                    expectedDims = nil
                }
                let jEntry = WalletJournalEntryState(
                    kind: .artwork,
                    target: targetEntry.target,
                    beforeDirectoryExisted: true,
                    beforeExisted: live != nil,
                    beforeSHA256: live?.sha256,
                    beforeBytes: live?.bytes ?? 0,
                    beforePermissions: live?.posixPermissions,
                    afterExisted: targetEntry.existed,
                    afterSHA256: targetEntry.sha256,
                    afterBytes: targetEntry.size,
                    expectedDimensions: expectedDims
                )
                artworkActions.append(
                    PlannedRestoreAction(
                        entry: jEntry,
                        payload: payload,
                        targetPermissions: targetEntry.metadata.posixPermissions ?? live?.posixPermissions,
                        format: descriptor.format
                    )
                )
            }

            var cacheActions: [PlannedRestoreAction] = []
            for targetEntry in targetManifest.cacheEntries.sorted(by: { $0.target < $1.target }) {
                guard let liveCache = liveCacheByKey[targetEntry.target], liveCache.directoryExisted else {
                    // System removed this cache directory; do not synthesize empty system cache directories.
                    continue
                }
                let afterExisted: Bool
                let afterPayload: Data?
                let afterSHA: String?
                let afterBytes: Int64
                if request.cacheConflictPolicy == .backupAndInvalidateCache {
                    afterExisted = true
                    afterPayload = WalletCacheConstants.invalidationMarkerData
                    afterSHA = WalletCacheConstants.invalidationMarkerSHA256
                    afterBytes = Int64(WalletCacheConstants.invalidationMarkerData.count)
                } else if targetEntry.existed {
                    afterExisted = true
                    afterPayload = validatedPayloads[entryKey(.cache, targetEntry.target)]
                    afterSHA = targetEntry.sha256
                    afterBytes = targetEntry.size
                } else {
                    afterExisted = false
                    afterPayload = nil
                    afterSHA = nil
                    afterBytes = 0
                }
                let jEntry = WalletJournalEntryState(
                    kind: .cache,
                    target: targetEntry.target,
                    beforeDirectoryExisted: true,
                    beforeExisted: liveCache.fileExisted,
                    beforeSHA256: liveCache.sha256,
                    beforeBytes: liveCache.bytes,
                    beforePermissions: liveCache.posixPermissions,
                    afterExisted: afterExisted,
                    afterSHA256: afterSHA,
                    afterBytes: afterBytes,
                    expectedDimensions: nil
                )
                cacheActions.append(
                    PlannedRestoreAction(
                        entry: jEntry,
                        payload: afterPayload,
                        targetPermissions: targetEntry.metadata.posixPermissions ?? liveCache.posixPermissions,
                        format: nil
                    )
                )
            }

            var journal = WalletTransactionJournal(
                taskID: taskID,
                operationKind: .restoreVersion,
                assetID: liveCard.asset.id,
                cardIdentity: liveCard.identity,
                phase: .prepared,
                subStage: .backupPublished,
                backupVersionID: preRestoreBackup.versionID,
                restoredFromVersionID: targetManifest.versionID,
                isRealDevicePassesRoot: lease.origin.isRealDevicePassesRoot,
                entries: artworkActions.map(\.entry) + cacheActions.map(\.entry)
            )
            try await journalStore.save(journal)
            await bindTransaction(journal.id)
            await reportStep(TaskStepUpdate(sequence: 3, status: .completed))

            var enteredMutationPhase = false
            do {
                // Step 4: Apply restored artwork and cache files for this card only.
                await reportStep(TaskStepUpdate(sequence: 4, status: .running))
                try Task.checkCancellation()

                journal.phase = .writing
                journal.subStage = .writingArtwork
                journal.updatedAt = Date()
                try await journalStore.save(journal)
                enteredMutationPhase = true

                for action in artworkActions {
                    let targetURL = artworkURL(
                        cardID: cardID,
                        fileName: action.entry.target,
                        cardsRoot: lease.cardsRootURL
                    )
                    journal.writtenTargets.append(entryKey(.artwork, action.entry.target))
                    journal.updatedAt = Date()
                    try await journalStore.save(journal)
                    if action.entry.afterExisted, let payload = action.payload {
                        try await fileAccess.writeRegularFileAtomically(
                            data: payload,
                            to: targetURL,
                            within: lease.cardsRootURL,
                            permissions: action.targetPermissions
                        )
                    } else {
                        try await fileAccess.removeRegularFileIfPresent(at: targetURL, within: lease.cardsRootURL)
                    }
                    journal.updatedAt = Date()
                    try await journalStore.save(journal)
                }

                journal.subStage = .restoringCache
                journal.updatedAt = Date()
                try await journalStore.save(journal)

                for action in cacheActions {
                    guard let cacheTarget = WalletCacheTarget.parse(canonicalKey: action.entry.target) else {
                        throw WalletError.disallowedTargetPath(action.entry.target)
                    }
                    let targetURL = cacheLeafURL(
                        cardID: cardID,
                        target: cacheTarget,
                        cardsRoot: lease.cardsRootURL
                    )
                    journal.writtenTargets.append(entryKey(.cache, action.entry.target))
                    journal.updatedAt = Date()
                    try await journalStore.save(journal)
                    if action.entry.afterExisted, let payload = action.payload {
                        try await fileAccess.writeRegularFileAtomically(
                            data: payload,
                            to: targetURL,
                            within: lease.cardsRootURL,
                            permissions: action.targetPermissions
                        )
                    } else {
                        try await fileAccess.removeRegularFileIfPresent(at: targetURL, within: lease.cardsRootURL)
                    }
                    journal.updatedAt = Date()
                    try await journalStore.save(journal)
                }
                await reportStep(TaskStepUpdate(sequence: 4, status: .completed))

                // Step 5: Independent uncached reread verification.
                await reportStep(TaskStepUpdate(sequence: 5, status: .running))
                journal.phase = .verifying
                journal.subStage = .verifyingReread
                journal.updatedAt = Date()
                try await journalStore.save(journal)
                try Task.checkCancellation()

                var verifiedArtworks: [WalletVerifiedFileResult] = []
                for action in artworkActions {
                    let targetURL = artworkURL(
                        cardID: cardID,
                        fileName: action.entry.target,
                        cardsRoot: lease.cardsRootURL
                    )
                    let reread = try await fileAccess.rereadRegularFileUncached(
                        at: targetURL,
                        within: lease.cardsRootURL
                    )
                    if action.entry.afterExisted {
                        guard let reread else {
                            throw WalletError.rereadVerificationFailed(
                                target: action.entry.target,
                                reason: "Restored artwork file missing on reread."
                            )
                        }
                        let digest = TextDiffEngine.sha256Hex(reread)
                        guard digest == action.entry.afterSHA256, Int64(reread.count) == action.entry.afterBytes else {
                            throw WalletError.rereadVerificationFailed(
                                target: action.entry.target,
                                reason: "Restored artwork SHA-256 mismatch."
                            )
                        }
                        let dims = action.format.flatMap { try? codec.inspectDimensions(data: reread, format: $0) }
                        if let expectedDims = action.entry.expectedDimensions, dims != expectedDims {
                            throw WalletError.rereadVerificationFailed(
                                target: action.entry.target,
                                reason: "Restored artwork decoded dimensions mismatch."
                            )
                        }
                        verifiedArtworks.append(
                            WalletVerifiedFileResult(
                                kind: .artwork,
                                target: action.entry.target,
                                existed: true,
                                sha256: digest,
                                bytes: Int64(reread.count),
                                verifiedDimensions: dims
                            )
                        )
                    } else {
                        guard reread == nil else {
                            throw WalletError.rereadVerificationFailed(
                                target: action.entry.target,
                                reason: "Expected removed artwork file still present on disk."
                            )
                        }
                        verifiedArtworks.append(
                            WalletVerifiedFileResult(
                                kind: .artwork,
                                target: action.entry.target,
                                existed: false,
                                sha256: nil,
                                bytes: 0,
                                verifiedDimensions: nil
                            )
                        )
                    }
                }

                var verifiedCaches: [WalletVerifiedFileResult] = []
                for action in cacheActions {
                    guard let cacheTarget = WalletCacheTarget.parse(canonicalKey: action.entry.target) else {
                        throw WalletError.disallowedTargetPath(action.entry.target)
                    }
                    let targetURL = cacheLeafURL(
                        cardID: cardID,
                        target: cacheTarget,
                        cardsRoot: lease.cardsRootURL
                    )
                    let reread = try await fileAccess.rereadRegularFileUncached(
                        at: targetURL,
                        within: lease.cardsRootURL
                    )
                    if action.entry.afterExisted {
                        guard let reread else {
                            throw WalletError.rereadVerificationFailed(
                                target: action.entry.target,
                                reason: "Restored cache file missing on reread."
                            )
                        }
                        let digest = TextDiffEngine.sha256Hex(reread)
                        guard digest == action.entry.afterSHA256, Int64(reread.count) == action.entry.afterBytes else {
                            throw WalletError.rereadVerificationFailed(
                                target: action.entry.target,
                                reason: "Restored cache SHA-256 mismatch."
                            )
                        }
                        verifiedCaches.append(
                            WalletVerifiedFileResult(
                                kind: .cache,
                                target: action.entry.target,
                                existed: true,
                                sha256: digest,
                                bytes: Int64(reread.count),
                                verifiedDimensions: nil
                            )
                        )
                    } else {
                        guard reread == nil else {
                            throw WalletError.rereadVerificationFailed(
                                target: action.entry.target,
                                reason: "Expected absent cache file still present after restore."
                            )
                        }
                        verifiedCaches.append(
                            WalletVerifiedFileResult(
                                kind: .cache,
                                target: action.entry.target,
                                existed: false,
                                sha256: nil,
                                bytes: 0,
                                verifiedDimensions: nil
                            )
                        )
                    }
                }

                let postCard = try await loadCard(
                    cardID: cardID,
                    lease: lease,
                    runtimeState: nil,
                    isBlocked: false
                )
                try verifyIdentityMatch(expected: liveCard.identity, actual: postCard.identity)
                await reportStep(TaskStepUpdate(sequence: 5, status: .completed, afterHash: postCard.baselineCompositeDigest))

                // Step 6: Commit restore version, update runtime state, finalize journal.
                await reportStep(TaskStepUpdate(sequence: 6, status: .running))
                let committedManifest = try await captureLiveBackupManifest(
                    card: postCard,
                    lease: lease,
                    taskID: taskID,
                    parentVersionID: preRestoreBackup.versionID,
                    direction: .restoreCommit,
                    pinnedOriginal: false,
                    note: request.note ?? "Restored version \(targetManifest.versionID.uuidString.prefix(8))"
                )

                let refreshState: WalletDisplayRefreshState = .restoredAwaitingWalletReopen
                try await updateCardRuntimeState(
                    card: postCard,
                    committedVersionID: committedManifest.versionID,
                    appliedAt: targetManifest.pinnedOriginal ? nil : Date(),
                    invalidatedCaches: request.cacheConflictPolicy == .backupAndInvalidateCache,
                    displayRefreshState: refreshState,
                    expectedCacheDigests: liveCacheDigestMap(for: postCard)
                )

                journal.phase = .completed
                journal.subStage = .finalized
                journal.updatedAt = Date()
                try await journalStore.save(journal)
                await reportStep(TaskStepUpdate(sequence: 6, status: .completed, afterHash: postCard.baselineCompositeDigest))

                return WalletRestoreReceipt(
                    taskID: taskID,
                    transactionID: journal.id,
                    cardID: cardID,
                    cardIdentity: postCard.identity,
                    restoredFromVersionID: targetManifest.versionID,
                    preRestoreBackupVersionID: preRestoreBackup.versionID,
                    committedVersionID: committedManifest.versionID,
                    restoredArtworkFiles: verifiedArtworks,
                    restoredCacheFiles: verifiedCaches,
                    regeneratedCachesDetected: regeneratedCaches,
                    isRealDevicePassesRoot: lease.origin.isRealDevicePassesRoot,
                    displayRefreshState: refreshState
                )
            } catch {
                try await handleMutationFailure(
                    error: error,
                    enteredMutationPhase: enteredMutationPhase,
                    journal: &journal,
                    lease: lease,
                    reportStep: reportStep
                )
                throw error
            }
        }
    }

    // MARK: - Rollback & Startup Recovery Helpers

    private func handleMutationFailure(
        error: Error,
        enteredMutationPhase: Bool,
        journal: inout WalletTransactionJournal,
        lease: WalletAuthorizedRootLease,
        reportStep: @escaping @Sendable (TaskStepUpdate) async -> Void
    ) async throws {
        if !enteredMutationPhase {
            journal.phase = .failed
            journal.errorMessage = error.localizedDescription
            journal.updatedAt = Date()
            try? await journalStore.save(journal)
            await reportStep(TaskStepUpdate(sequence: 4, status: .failed, detail: error.localizedDescription))
            return
        }

        journal.phase = .rollingBack
        journal.subStage = .rollingBackCache
        journal.errorMessage = error.localizedDescription
        journal.updatedAt = Date()
        try? await journalStore.save(journal)

        do {
            let snapshotJournal = journal
            try await Task<Void, Error> { [self] in
                try await self.performVerifiedRollback(journal: snapshotJournal, lease: lease)
            }.value
            journal.phase = .failed
            journal.subStage = .finalized
            journal.updatedAt = Date()
            try? await journalStore.save(journal)
            await reportStep(
                TaskStepUpdate(sequence: 5, status: .failed, detail: "Rolled back: \(error.localizedDescription)")
            )
        } catch let rollbackError {
            journal.needsManualResolution = true
            journal.errorMessage = "Rollback failed: \(rollbackError.localizedDescription)"
            journal.updatedAt = Date()
            try? await journalStore.save(journal)
            await reportStep(TaskStepUpdate(sequence: 5, status: .failed, detail: journal.errorMessage))
            throw WalletError.rollbackFailed(
                cardID: journal.cardIdentity.cardID,
                originalError: error.localizedDescription,
                rollbackError: rollbackError.localizedDescription
            )
        }
    }

    private func performVerifiedRollback(
        journal: WalletTransactionJournal,
        lease: WalletAuthorizedRootLease
    ) async throws {
        let cardID = journal.cardIdentity.cardID
        let entryByKey = Dictionary(
            uniqueKeysWithValues: journal.entries.map { (entryKey($0.kind, $0.target), $0) }
        )

        // Roll back in reverse order of written targets; if writtenTargets is empty (e.g. crash recovery),
        // roll back all entries in reverse order (caches first, then artwork).
        let keysToRollback: [String]
        if journal.writtenTargets.isEmpty {
            keysToRollback = journal.entries.reversed().map { entryKey($0.kind, $0.target) }
        } else {
            var ordered: [String] = []
            var seen: Set<String> = []
            for key in journal.writtenTargets.reversed() where !seen.contains(key) {
                seen.insert(key)
                ordered.append(key)
            }
            keysToRollback = ordered
        }

        for key in keysToRollback {
            guard let entry = entryByKey[key] else { continue }
            if entry.kind == .cache,
               let cacheTarget = WalletCacheTarget.parse(canonicalKey: entry.target) {
                let dirURL = lease.cardsRootURL.appendingPathComponent(
                    "\(cardID)\(cacheTarget.directoryKind.rawValue)",
                    isDirectory: true
                )
                let dirStat = try await fileAccess.statItem(at: dirURL, within: lease.cardsRootURL)
                guard dirStat.existed && dirStat.isDirectory && !dirStat.isSymbolicLink else {
                    continue
                }
            }
            let targetURL = try urlForJournalEntry(entry, cardID: cardID, cardsRoot: lease.cardsRootURL)
            if entry.beforeExisted {
                guard let beforeSHA = entry.beforeSHA256 else {
                    throw WalletError.backupBlobCorrupted(target: entry.target, expectedSHA256: "missing", actualSHA256: nil)
                }
                let originalData = try await blobStore.read(digest: beforeSHA)
                let actualBlobDigest = TextDiffEngine.sha256Hex(originalData)
                guard actualBlobDigest == beforeSHA, Int64(originalData.count) == entry.beforeBytes else {
                    throw WalletError.backupBlobCorrupted(
                        target: entry.target,
                        expectedSHA256: beforeSHA,
                        actualSHA256: actualBlobDigest
                    )
                }
                try await fileAccess.writeRegularFileAtomically(
                    data: originalData,
                    to: targetURL,
                    within: lease.cardsRootURL,
                    permissions: entry.beforePermissions
                )
                guard let reread = try await fileAccess.rereadRegularFileUncached(
                    at: targetURL,
                    within: lease.cardsRootURL
                ) else {
                    throw WalletError.rereadVerificationFailed(
                        target: entry.target,
                        reason: "Rollback file missing on independent reread."
                    )
                }
                let rereadDigest = TextDiffEngine.sha256Hex(reread)
                guard rereadDigest == beforeSHA, Int64(reread.count) == entry.beforeBytes else {
                    throw WalletError.rereadVerificationFailed(
                        target: entry.target,
                        reason: "Rollback reread digest mismatch."
                    )
                }
            } else {
                try await fileAccess.removeRegularFileIfPresent(at: targetURL, within: lease.cardsRootURL)
                let reread = try await fileAccess.rereadRegularFileUncached(
                    at: targetURL,
                    within: lease.cardsRootURL
                )
                guard reread == nil else {
                    throw WalletError.rereadVerificationFailed(
                        target: entry.target,
                        reason: "Rollback failed to remove newly created file."
                    )
                }
            }
        }
    }

    private enum SingleRecoveryOutcome: Sendable {
        case completed(WalletTransactionJournal)
        case rolledBack(WalletTransactionJournal)
        case blocked(WalletTransactionJournal)
    }

    private func recoverSingleJournal(_ input: WalletTransactionJournal) async throws -> SingleRecoveryOutcome {
        try await withRootLease(forWrite: true) { lease in
            var journal = input
            let cardID = journal.cardIdentity.cardID

            // Verify card still exists and identity matches before touching any bytes.
            let liveCard: WalletCard
            do {
                liveCard = try await loadCard(
                    cardID: cardID,
                    lease: lease,
                    runtimeState: nil,
                    isBlocked: false
                )
                try verifyIdentityMatch(expected: journal.cardIdentity, actual: liveCard.identity)
            } catch {
                return try await markJournalBlocked(
                    &journal,
                    summary: "Card identity check failed during recovery: \(error.localizedDescription)"
                )
            }

            var allMatchBefore = true
            var allMatchAfter = true
            var allKnownState = true
            var unknownKeys: [String] = []
            var observations: [String] = []

            for entry in journal.entries {
                let snap = try await snapshotForJournalEntry(entry, cardID: cardID, cardsRoot: lease.cardsRootURL)
                let isBefore = entry.matchesBefore(snap)
                let isAfter = entry.matchesAfter(snap)
                if !isBefore { allMatchBefore = false }
                if !isAfter { allMatchAfter = false }
                if !isBefore && !isAfter {
                    allKnownState = false
                    unknownKeys.append(entryKey(entry.kind, entry.target))
                    observations.append("\(entry.target): observed=\(snap.sha256?.prefix(12) ?? "absent")")
                }
            }

            // In-place writes can tear mid-file if the process dies:
            // the target is then neither before nor after, but the
            // intent-first journal named it in writtenTargets before
            // mutation, so it is our torn write, not external
            // modification — roll it back from backup. Unknown
            // targets the journal never claimed still block.
            let tornOnlyWritten = !unknownKeys.isEmpty
                && unknownKeys.allSatisfy { journal.writtenTargets.contains($0) }
            let canRollBack = allKnownState || tornOnlyWritten

            if journal.phase == .rollingBack {
                if allMatchBefore {
                    journal.phase = .failed
                    journal.subStage = .finalized
                    journal.recoveryDiagnosis = .untouched
                    journal.errorMessage = journal.errorMessage ?? "Interrupted rollback already restored original card state."
                    journal.updatedAt = Date()
                    try await journalStore.save(journal)
                    await updateLinkedTask(taskID: journal.taskID, state: .failed, resultVersionID: nil, errorSummary: journal.errorMessage)
                    return .rolledBack(journal)
                } else if canRollBack {
                    var rollbackCopy = journal
                    rollbackCopy.writtenTargets = journal.entries.map { entryKey($0.kind, $0.target) }
                    // Intent-first: persist the rollback claim before
                    // rewriting, so a crash mid-rollback is recognized
                    // as our torn write, not external modification.
                    rollbackCopy.phase = .rollingBack
                    try await journalStore.save(rollbackCopy)
                    try await performVerifiedRollback(journal: rollbackCopy, lease: lease)
                    journal.phase = .failed
                    journal.subStage = .finalized
                    journal.recoveryDiagnosis = .untouched
                    journal.errorMessage = "Completed interrupted rollback and verified original card state."
                    journal.updatedAt = Date()
                    try await journalStore.save(journal)
                    await updateLinkedTask(taskID: journal.taskID, state: .failed, resultVersionID: nil, errorSummary: journal.errorMessage)
                    return .rolledBack(journal)
                } else {
                    return try await markJournalBlocked(&journal, summary: observations.joined(separator: "; "))
                }
            }

            // `.prepared` must never auto-complete even if before == after.
            let hasDistinctTarget = journal.entries.contains {
                $0.beforeExisted != $0.afterExisted || $0.beforeSHA256 != $0.afterSHA256
            }
            let canAutoComplete = allMatchAfter && (
                journal.phase == .verifying ||
                (journal.phase == .writing && hasDistinctTarget)
            )

            if canAutoComplete {
                // Confirm decoded artwork dimensions match before finalizing auto-complete.
                var dimensionsOK = true
                for entry in journal.entries where entry.kind == .artwork && entry.afterExisted {
                    if let expectedDims = entry.expectedDimensions,
                       let descriptor = WalletArtworkRules.classify(fileName: entry.target) {
                        let url = artworkURL(cardID: cardID, fileName: entry.target, cardsRoot: lease.cardsRootURL)
                        if let bytes = try await fileAccess.rereadRegularFileUncached(at: url, within: lease.cardsRootURL),
                           let actualDims = try? codec.inspectDimensions(data: bytes, format: descriptor.format),
                           actualDims == expectedDims {
                            continue
                        }
                        dimensionsOK = false
                        break
                    }
                }
                if dimensionsOK {
                    let committed = try await captureLiveBackupManifest(
                        card: liveCard,
                        lease: lease,
                        taskID: journal.taskID,
                        parentVersionID: journal.backupVersionID,
                        direction: .recoveryCommit,
                        pinnedOriginal: false,
                        note: "Finalized already-committed Wallet transaction during startup recovery"
                    )
                    try await updateCardRuntimeState(
                        card: liveCard,
                        committedVersionID: committed.versionID,
                        appliedAt: journal.operationKind == .replaceArtwork ? Date() : nil,
                        invalidatedCaches: journal.operationKind == .replaceArtwork,
                        displayRefreshState: journal.operationKind == .replaceArtwork
                            ? .writtenAwaitingWalletReopen
                            : .restoredAwaitingWalletReopen,
                        expectedCacheDigests: liveCacheDigestMap(for: liveCard)
                    )
                    journal.phase = .completed
                    journal.subStage = .finalized
                    journal.recoveryDiagnosis = .alreadyCommitted
                    journal.updatedAt = Date()
                    try await journalStore.save(journal)
                    await updateLinkedTask(taskID: journal.taskID, state: .completed, resultVersionID: committed.versionID, errorSummary: nil)
                    return .completed(journal)
                }
            }

            if allMatchBefore {
                journal.phase = .failed
                journal.subStage = .finalized
                journal.recoveryDiagnosis = .untouched
                journal.errorMessage = journal.errorMessage ?? "Interrupted before disk changes; original card verified intact."
                journal.updatedAt = Date()
                try await journalStore.save(journal)
                await updateLinkedTask(taskID: journal.taskID, state: .failed, resultVersionID: nil, errorSummary: journal.errorMessage)
                return .rolledBack(journal)
            }

            if canRollBack && journal.phase != .prepared {
                // Partial write (some files updated to `after`, others still `before`):
                // cleanly roll back all entries to verified `before` state.
                var rollbackCopy = journal
                rollbackCopy.writtenTargets = journal.entries.map { entryKey($0.kind, $0.target) }
                rollbackCopy.phase = .rollingBack
                try await journalStore.save(rollbackCopy)
                try await performVerifiedRollback(journal: rollbackCopy, lease: lease)
                journal.phase = .failed
                journal.subStage = .finalized
                journal.recoveryDiagnosis = .untouched
                journal.errorMessage = "Rolled back interrupted partial Wallet transaction and verified original state."
                journal.updatedAt = Date()
                try await journalStore.save(journal)
                await updateLinkedTask(taskID: journal.taskID, state: .failed, resultVersionID: nil, errorSummary: journal.errorMessage)
                return .rolledBack(journal)
            }

            return try await markJournalBlocked(&journal, summary: observations.joined(separator: "; "))
        }
    }

    private func markJournalBlocked(
        _ journal: inout WalletTransactionJournal,
        summary: String
    ) async throws -> SingleRecoveryOutcome {
        journal.needsManualResolution = true
        journal.recoveryDiagnosis = .externalModification
        journal.observedSummaryAtRecovery = summary
        journal.errorMessage = "External modification or card mismatch detected during interrupted transaction; automatic overwrite blocked."
        journal.updatedAt = Date()
        try await journalStore.save(journal)
        await updateLinkedTask(
            taskID: journal.taskID,
            state: .blockedForManualResolution,
            resultVersionID: nil,
            errorSummary: journal.errorMessage
        )
        return .blocked(journal)
    }

    // MARK: - Card & Manifest Internals

    private func loadCard(
        cardID: String,
        lease: WalletAuthorizedRootLease,
        runtimeState: WalletCardRuntimeState?,
        isBlocked: Bool
    ) async throws -> WalletCard {
        let passDirName = "\(cardID).pkpass"
        let passDirURL = lease.cardsRootURL.appendingPathComponent(passDirName, isDirectory: true)
        let dirStat = try await fileAccess.statItem(at: passDirURL, within: lease.cardsRootURL)
        guard dirStat.existed else {
            throw WalletError.cardNotFound(cardID: cardID)
        }
        guard dirStat.isDirectory && !dirStat.isSymbolicLink else {
            throw WalletError.nonRegularFileDetected(path: passDirURL.path)
        }

        let passJSONURL = passDirURL.appendingPathComponent("pass.json", isDirectory: false)
        // Bounded reads on the automatic scan path: an oversized
        // file must not load fully before thumbnail caps apply.
        guard let passJSONData = try await fileAccess.readRegularFile(
            at: passJSONURL, within: lease.cardsRootURL, maxBytes: 4 * 1024 * 1024) else {
            throw WalletError.invalidPassBundle(
                cardID: cardID, reason: "Missing or oversized pass.json.")
        }
        guard let jsonObject = try? JSONSerialization.jsonObject(with: passJSONData) as? [String: Any] else {
            throw WalletError.invalidPassBundle(cardID: cardID, reason: "Malformed pass.json.")
        }

        // Cap display text: a malformed pass must not hang layout.
        // Redact long digit runs in every pass-derived display
        // string: a full PAN smuggled into logoText/description
        // must not display verbatim past the tail-digits guard
        // (stage 15). Runs of 7+ digits (allowing space/dash
        // separators) collapse to bullets.
        let organization = Self.redactLongDigitRuns(
            String((jsonObject["organizationName"] as? String ?? "").prefix(128)))
        let logoText = Self.redactLongDigitRuns(
            String((jsonObject["logoText"] as? String ?? "").prefix(128)))
        let descriptionText = Self.redactLongDigitRuns(
            String((jsonObject["description"] as? String ?? "").prefix(256)))
        let passTypeIdentifier = jsonObject["passTypeIdentifier"] as? String ?? ""
        let serialNumber = jsonObject["serialNumber"] as? String ?? ""
        var network = ""
        var tailDigits: String?
        if let payment = jsonObject["paymentInformation"] as? [String: Any] {
            // Network is a brand name, never a number: redact any
            // long digit run so a malformed pass cannot smuggle a
            // full PAN past the tail-digits guard.
            let rawNetwork = payment["network"] as? String ?? ""
            network = rawNetwork.filter(\.isNumber).count >= 5
                ? "" : String(rawNetwork.prefix(32))
            // Only a published suffix, validated to 2-4 digits; never
            // derive or expose anything longer.
            for key in ["primaryAccountNumberSuffix", "accountNumberSuffix",
                        "lastFourDigits", "cardNumberSuffix"] {
                if let raw = payment[key] as? String {
                    let digits = raw.filter(\.isNumber)
                    if digits.count == raw.count, (2...4).contains(digits.count) {
                        tailDigits = digits
                        break
                    }
                }
            }
        }
        // Never fall back to nfc.message for display: it is an NFC
        // payload, not a network name, and may carry account
        // identifiers (stage 9 privacy).
        let title = !logoText.isEmpty ? logoText : (!descriptionText.isEmpty ? descriptionText : organization)

        let manifestURL = passDirURL.appendingPathComponent("manifest.json", isDirectory: false)
        let manifestStat = try await fileAccess.statItem(at: manifestURL, within: lease.cardsRootURL)
        if manifestStat.existed, manifestStat.size > 4 * 1024 * 1024 {
            throw WalletError.invalidPassBundle(
                cardID: cardID, reason: "Oversized manifest.json.")
        }
        let bundleManifestData = try await fileAccess.readRegularFile(
            at: manifestURL, within: lease.cardsRootURL, maxBytes: 4 * 1024 * 1024)

        let identity = WalletCardIdentity(
            deviceID: lease.deviceID,
            cardID: cardID,
            passTypeIdentifier: passTypeIdentifier,
            serialNumber: serialNumber,
            passJSONDigest: TextDiffEngine.sha256Hex(passJSONData),
            bundleManifestDigest: bundleManifestData.map { TextDiffEngine.sha256Hex($0) },
            directoryFileID: dirStat.fileID
        )

        // Enumerate whitelisted artwork resources inside `<cardID>.pkpass`.
        let passFiles = try await fileAccess.listDirectoryNames(at: passDirURL, within: lease.cardsRootURL)
        var artworks: [WalletArtworkResource] = []
        for fileName in passFiles {
            guard let descriptor = WalletArtworkRules.classify(fileName: fileName) else { continue }
            let fileURL = passDirURL.appendingPathComponent(fileName, isDirectory: false)
            let fileStat = try await fileAccess.statItem(at: fileURL, within: lease.cardsRootURL)
            guard fileStat.existed, fileStat.isRegularFile, !fileStat.isSymbolicLink else {
                throw WalletError.nonRegularFileDetected(path: fileURL.path)
            }
            if fileStat.size > 32 * 1024 * 1024 {
                throw WalletError.invalidPassBundle(
                    cardID: cardID, reason: "Oversized artwork \(fileName).")
            }
            guard let data = try await fileAccess.readRegularFile(
                at: fileURL, within: lease.cardsRootURL, maxBytes: 32 * 1024 * 1024) else {
                continue
            }
            let dims = try? codec.inspectDimensions(data: data, format: descriptor.format)
            artworks.append(
                WalletArtworkResource(
                    fileName: fileName,
                    stem: descriptor.stem,
                    format: descriptor.format,
                    scale: descriptor.scale,
                    sha256: TextDiffEngine.sha256Hex(data),
                    bytes: Int64(data.count),
                    dimensions: dims,
                    posixPermissions: fileStat.posixPermissions
                )
            )
        }
        artworks.sort { lhs, rhs in
            if lhs.stem.selectionPriority != rhs.stem.selectionPriority {
                return lhs.stem.selectionPriority < rhs.stem.selectionPriority
            }
            if lhs.scale.rawValue != rhs.scale.rawValue {
                return lhs.scale.rawValue > rhs.scale.rawValue
            }
            if lhs.format != rhs.format {
                return lhs.format == .png
            }
            return lhs.fileName < rhs.fileName
        }

        // Enumerate sibling cache directories (`.cache`, `.pkcache`) and leaf files.
        var caches: [WalletCacheResource] = []
        for dirKind in WalletCacheDirectoryKind.allCases {
            let cacheDirURL = lease.cardsRootURL.appendingPathComponent("\(cardID)\(dirKind.rawValue)", isDirectory: true)
            let cacheDirStat = try await fileAccess.statItem(at: cacheDirURL, within: lease.cardsRootURL)
            if cacheDirStat.existed && (!cacheDirStat.isDirectory || cacheDirStat.isSymbolicLink) {
                throw WalletError.nonRegularFileDetected(path: cacheDirURL.path)
            }
            for leaf in WalletCacheLeaf.allCases {
                let target = WalletCacheTarget(directoryKind: dirKind, leaf: leaf)
                if !cacheDirStat.existed {
                    caches.append(
                        WalletCacheResource(
                            target: target,
                            directoryExisted: false,
                            fileExisted: false,
                            sha256: nil,
                            bytes: 0,
                            posixPermissions: nil
                        )
                    )
                } else {
                    let leafURL = cacheDirURL.appendingPathComponent(leaf.rawValue, isDirectory: false)
                    let leafStat = try await fileAccess.statItem(at: leafURL, within: lease.cardsRootURL)
                    if !leafStat.existed {
                        caches.append(
                            WalletCacheResource(
                                target: target,
                                directoryExisted: true,
                                fileExisted: false,
                                sha256: nil,
                                bytes: 0,
                                posixPermissions: nil
                            )
                        )
                    } else {
                        guard leafStat.isRegularFile && !leafStat.isSymbolicLink else {
                            throw WalletError.nonRegularFileDetected(path: leafURL.path)
                        }
                        // Oversized leaf: record stat bytes with no
                        // digest (never hash an empty stand-in).
                        let raw = leafStat.size > 32 * 1024 * 1024
                            ? nil
                            : try await fileAccess.readRegularFile(
                                at: leafURL, within: lease.cardsRootURL,
                                maxBytes: 32 * 1024 * 1024)
                        caches.append(
                            WalletCacheResource(
                                target: target,
                                directoryExisted: true,
                                fileExisted: true,
                                sha256: raw.map { TextDiffEngine.sha256Hex($0) },
                                bytes: leafStat.size,
                                posixPermissions: leafStat.posixPermissions
                            )
                        )
                    }
                }
            }
        }

        let isApplePaymentIssuer = organization.localizedCaseInsensitiveContains("Apple")
            || passTypeIdentifier.lowercased().contains("paymentpass.com.apple")
        let replaceability: WalletCardReplaceability
        if artworks.isEmpty {
            if isApplePaymentIssuer {
                replaceability = .realtimeMetalOnly(
                    reason: "Apple Card and Apple Cash render in real time with Metal and have no static card artwork."
                )
            } else {
                replaceability = .noReplaceableArtwork
            }
        } else if isApplePaymentIssuer {
            replaceability = .replaceableWithRealtimeWarning(
                artworkCount: artworks.count,
                reason: "Apple-issued payment pass may render dynamically in Metal."
            )
        } else {
            replaceability = .replaceable(artworkCount: artworks.count)
        }

        let primary = artworks.first
        let compositeDigest = WalletCard.computeCompositeDigest(artworkResources: artworks)

        let effectiveRefreshState: WalletDisplayRefreshState
        if isBlocked {
            effectiveRefreshState = .blockedForRecovery
        } else if let runtimeState {
            let hasRegen = caches.contains { isSystemRegenerated(cache: $0, runtimeState: runtimeState, targetEntry: nil) }
            effectiveRefreshState = hasRegen ? .cacheRegenerated : runtimeState.displayRefreshState
        } else {
            effectiveRefreshState = .original
        }

        return WalletCard(
            identity: identity,
            passDirectoryName: passDirName,
            organization: organization,
            title: title,
            descriptionText: descriptionText,
            network: network,
            artworkResources: artworks,
            cacheResources: caches,
            primaryArtworkFileName: primary?.fileName,
            primaryArtworkDigest: primary?.sha256,
            baselineCompositeDigest: compositeDigest,
            replaceability: replaceability,
            appliedAt: runtimeState?.appliedAt,
            cacheRegeneratedAt: runtimeState?.cacheRegeneratedAt,
            displayRefreshState: effectiveRefreshState,
            isBlockedForRecovery: isBlocked,
            tailDigits: tailDigits,
            directoryModifiedAt: dirStat.modificationDate
        )
    }

    private func captureLiveBackupManifest(
        card: WalletCard,
        lease: WalletAuthorizedRootLease,
        taskID: UUID,
        parentVersionID: UUID? = nil,
        direction: VersionDirection,
        pinnedOriginal: Bool,
        note: String?
    ) async throws -> WalletBackupManifest {
        var manifestEntries: [WalletBackupManifestEntry] = []
        var versionEntries: [VersionEntry] = []

        for artwork in card.artworkResources.sorted(by: { $0.fileName < $1.fileName }) {
            let url = artworkURL(cardID: card.id, fileName: artwork.fileName, cardsRoot: lease.cardsRootURL)
            guard let data = try await fileAccess.readRegularFile(
                at: url, within: lease.cardsRootURL, maxBytes: 32 * 1024 * 1024) else {
                throw WalletError.baselineMismatch(
                    cardID: card.id,
                    expectedDigest: artwork.sha256,
                    actualDigest: "absent"
                )
            }
            let liveDigest = TextDiffEngine.sha256Hex(data)
            guard liveDigest == artwork.sha256 else {
                throw WalletError.baselineMismatch(
                    cardID: card.id,
                    expectedDigest: artwork.sha256,
                    actualDigest: liveDigest
                )
            }
            let blob = try await blobStore.store(data: data)
            manifestEntries.append(
                WalletBackupManifestEntry(
                    kind: .artwork,
                    target: artwork.fileName,
                    existed: true,
                    storage: blob.digest,
                    size: blob.bytes,
                    sha256: blob.digest,
                    metadata: WalletFileMetadata(
                        format: artwork.format,
                        scale: artwork.scale,
                        dimensions: artwork.dimensions,
                        posixPermissions: artwork.posixPermissions
                    )
                )
            )
            versionEntries.append(
                VersionEntry(
                    relativePath: "\(card.id).pkpass/\(artwork.fileName)",
                    existed: true,
                    blobDigest: blob.digest,
                    bytes: blob.bytes
                )
            )
        }

        for cache in card.cacheResources {
            if cache.directoryExisted && cache.fileExisted {
                let url = cacheLeafURL(cardID: card.id, target: cache.target, cardsRoot: lease.cardsRootURL)
                // Bounded like scan: an oversize leaf must fail
                // honestly, never jetsam the backup or be recorded
                // as an empty existed file (stage 14).
                guard cache.bytes <= 32 * 1024 * 1024,
                      let data = try await fileAccess.readRegularFile(
                          at: url, within: lease.cardsRootURL,
                          maxBytes: 32 * 1024 * 1024)
                else {
                    throw WalletError.ioFailed(NSLocalizedString("wallet.error.cache_oversize", comment: ""))
                }
                let blob = try await blobStore.store(data: data)
                manifestEntries.append(
                    WalletBackupManifestEntry(
                        kind: .cache,
                        target: cache.target.canonicalKey,
                        existed: true,
                        storage: blob.digest,
                        size: blob.bytes,
                        sha256: blob.digest,
                        metadata: WalletFileMetadata(
                            posixPermissions: cache.posixPermissions,
                            cacheDirectoryExisted: true
                        )
                    )
                )
                versionEntries.append(
                    VersionEntry(
                        relativePath: "\(card.id)\(cache.target.directoryKind.rawValue)/\(cache.target.leaf.rawValue)",
                        existed: true,
                        blobDigest: blob.digest,
                        bytes: blob.bytes
                    )
                )
            } else {
                manifestEntries.append(
                    WalletBackupManifestEntry(
                        kind: .cache,
                        target: cache.target.canonicalKey,
                        existed: false,
                        storage: nil,
                        size: 0,
                        sha256: nil,
                        metadata: WalletFileMetadata(
                            posixPermissions: nil,
                            cacheDirectoryExisted: cache.directoryExisted
                        )
                    )
                )
                versionEntries.append(
                    VersionEntry(
                        relativePath: "\(card.id)\(cache.target.directoryKind.rawValue)/\(cache.target.leaf.rawValue)",
                        existed: false,
                        blobDigest: nil,
                        bytes: 0
                    )
                )
            }
        }

        let resolvedParentID: UUID?
        if let parentVersionID {
            resolvedParentID = parentVersionID
        } else {
            resolvedParentID = try await versionStore.latestVersion(for: card.asset.id)?.id
        }

        let versionID = UUID()
        let now = Date()
        let walletManifest = WalletBackupManifest(
            schema: 1,
            deviceRef: card.identity.deviceID,
            cardID: card.id,
            cardName: card.displayName,
            cardIdentity: card.identity,
            versionID: versionID,
            parentVersionID: resolvedParentID,
            createdAt: now,
            direction: direction,
            baseDigest: card.baselineCompositeDigest,
            taskID: taskID,
            pinnedOriginal: pinnedOriginal,
            entries: manifestEntries,
            note: note
        )
        try await backupStore.saveManifest(walletManifest)

        let globalVersionManifest = VersionManifest(
            schemaVersion: 1,
            versionID: versionID,
            assetID: card.asset.id,
            parentVersionID: resolvedParentID,
            direction: direction,
            taskID: taskID,
            createdAt: now,
            note: note,
            entries: versionEntries
        )
        _ = try await versionStore.save(
            manifest: globalVersionManifest,
            relativePath: "\(card.id).pkpass",
            pinned: pinnedOriginal
        )

        return walletManifest
    }

    private func validateManifestAndLoadPayloads(
        manifest: WalletBackupManifest,
        expectedIdentity: WalletCardIdentity
    ) async throws -> [String: Data] {
        guard manifest.schema == 1 else {
            throw WalletError.backupManifestInvalid(reason: "Unsupported manifest schema \(manifest.schema).")
        }
        guard manifest.cardID == expectedIdentity.cardID else {
            throw WalletError.cardIdentityMismatch(
                expectedCardID: expectedIdentity.cardID,
                actualCardID: manifest.cardID,
                reason: "Backup manifest belongs to a different cardID."
            )
        }
        try verifyIdentityMatch(expected: expectedIdentity, actual: manifest.cardIdentity)
        guard !manifest.artworkEntries.isEmpty else {
            throw WalletError.backupManifestInvalid(reason: "Backup manifest contains no artwork entries.")
        }

        var payloads: [String: Data] = [:]
        for entry in manifest.entries {
            switch entry.kind {
            case .artwork:
                guard let descriptor = WalletArtworkRules.classify(fileName: entry.target) else {
                    throw WalletError.disallowedTargetPath(entry.target)
                }
                if entry.existed {
                    guard let storage = entry.storage, let expectedSHA = entry.sha256 else {
                        throw WalletError.backupManifestInvalid(reason: "Artwork entry \(entry.target) missing storage/sha256.")
                    }
                    let data: Data
                    do {
                        data = try await blobStore.read(digest: storage)
                    } catch {
                        throw WalletError.backupBlobCorrupted(target: entry.target, expectedSHA256: expectedSHA, actualSHA256: nil)
                    }
                    let actualSHA = TextDiffEngine.sha256Hex(data)
                    guard actualSHA == expectedSHA, Int64(data.count) == entry.size, !data.isEmpty else {
                        throw WalletError.backupBlobCorrupted(
                            target: entry.target,
                            expectedSHA256: expectedSHA,
                            actualSHA256: actualSHA
                        )
                    }
                    _ = try codec.inspectDimensions(data: data, format: descriptor.format)
                    payloads[entryKey(.artwork, entry.target)] = data
                }

            case .cache:
                guard WalletCacheTarget.parse(canonicalKey: entry.target) != nil else {
                    throw WalletError.disallowedTargetPath(entry.target)
                }
                if entry.existed {
                    guard let storage = entry.storage, let expectedSHA = entry.sha256 else {
                        throw WalletError.backupManifestInvalid(reason: "Cache entry \(entry.target) missing storage/sha256.")
                    }
                    let data: Data
                    do {
                        data = try await blobStore.read(digest: storage)
                    } catch {
                        throw WalletError.backupBlobCorrupted(target: entry.target, expectedSHA256: expectedSHA, actualSHA256: nil)
                    }
                    let actualSHA = TextDiffEngine.sha256Hex(data)
                    guard actualSHA == expectedSHA, Int64(data.count) == entry.size else {
                        throw WalletError.backupBlobCorrupted(
                            target: entry.target,
                            expectedSHA256: expectedSHA,
                            actualSHA256: actualSHA
                        )
                    }
                    payloads[entryKey(.cache, entry.target)] = data
                }
            }
        }
        return payloads
    }

    private func applyManifestEntry(
        entry: WalletBackupManifestEntry,
        payload: Data?,
        cardID: String,
        lease: WalletAuthorizedRootLease
    ) async throws {
        switch entry.kind {
        case .artwork:
            let url = artworkURL(cardID: cardID, fileName: entry.target, cardsRoot: lease.cardsRootURL)
            if entry.existed, let payload {
                try await fileAccess.writeRegularFileAtomically(
                    data: payload,
                    to: url,
                    within: lease.cardsRootURL,
                    permissions: entry.metadata.posixPermissions
                )
            } else {
                try await fileAccess.removeRegularFileIfPresent(at: url, within: lease.cardsRootURL)
            }

        case .cache:
            guard let target = WalletCacheTarget.parse(canonicalKey: entry.target) else {
                throw WalletError.disallowedTargetPath(entry.target)
            }
            let dirURL = lease.cardsRootURL.appendingPathComponent("\(cardID)\(target.directoryKind.rawValue)", isDirectory: true)
            let dirStat = try await fileAccess.statItem(at: dirURL, within: lease.cardsRootURL)
            guard dirStat.existed && dirStat.isDirectory && !dirStat.isSymbolicLink else {
                return
            }
            let url = cacheLeafURL(cardID: cardID, target: target, cardsRoot: lease.cardsRootURL)
            if entry.existed, let payload {
                try await fileAccess.writeRegularFileAtomically(
                    data: payload,
                    to: url,
                    within: lease.cardsRootURL,
                    permissions: entry.metadata.posixPermissions
                )
            } else {
                try await fileAccess.removeRegularFileIfPresent(at: url, within: lease.cardsRootURL)
            }
        }
    }

    private func verifyManifestEntryOnDisk(
        entry: WalletBackupManifestEntry,
        cardID: String,
        lease: WalletAuthorizedRootLease
    ) async throws {
        let url: URL
        switch entry.kind {
        case .artwork:
            url = artworkURL(cardID: cardID, fileName: entry.target, cardsRoot: lease.cardsRootURL)
        case .cache:
            guard let target = WalletCacheTarget.parse(canonicalKey: entry.target) else {
                throw WalletError.disallowedTargetPath(entry.target)
            }
            let dirURL = lease.cardsRootURL.appendingPathComponent("\(cardID)\(target.directoryKind.rawValue)", isDirectory: true)
            let dirStat = try await fileAccess.statItem(at: dirURL, within: lease.cardsRootURL)
            guard dirStat.existed && dirStat.isDirectory && !dirStat.isSymbolicLink else {
                return
            }
            url = cacheLeafURL(cardID: cardID, target: target, cardsRoot: lease.cardsRootURL)
        }

        let reread = try await fileAccess.rereadRegularFileUncached(at: url, within: lease.cardsRootURL)
        if entry.existed {
            guard let reread else {
                throw WalletError.rereadVerificationFailed(target: entry.target, reason: "Missing after forced restore.")
            }
            let digest = TextDiffEngine.sha256Hex(reread)
            guard digest == entry.sha256, Int64(reread.count) == entry.size else {
                throw WalletError.rereadVerificationFailed(target: entry.target, reason: "Digest mismatch after forced restore.")
            }
        } else {
            guard reread == nil else {
                throw WalletError.rereadVerificationFailed(target: entry.target, reason: "Unexpected file present after forced restore.")
            }
        }
    }

    // MARK: - Small Utility Helpers

    private func withRootLease<T: Sendable>(
        forWrite: Bool,
        operation: (WalletAuthorizedRootLease) async throws -> T
    ) async throws -> T {
        let lease = try await rootAccess.acquireCardsRoot(forWrite: forWrite)
        do {
            let value = try await operation(lease)
            await rootAccess.releaseCardsRoot(lease)
            return value
        } catch {
            await rootAccess.releaseCardsRoot(lease)
            throw error
        }
    }

    private func verifyIdentityMatch(expected: WalletCardIdentity, actual: WalletCardIdentity) throws {
        guard expected.matchesCoreIdentity(actual) else {
            throw WalletError.cardIdentityMismatch(
                expectedCardID: expected.cardID,
                actualCardID: actual.cardID,
                reason: expected.mismatchDescription(against: actual)
            )
        }
    }

    private func evaluateCapability(
        lease: WalletAuthorizedRootLease,
        cardCount: Int,
        replaceableCount: Int,
        issueCount: Int
    ) -> WalletCapabilityState {
        if cardCount == 0 && issueCount == 0 {
            return .unavailable(reason: .noCardsInstalled)
        }
        switch lease.origin {
        case .systemPassesRoot(let backend):
            if lease.origin.isRealDevicePassesRoot {
                return .verifiedDevicePasses(
                    backend: backend,
                    passesRootPath: lease.cardsRootURL.path,
                    cardCount: cardCount,
                    replaceableCardCount: replaceableCount
                )
            }
            // Simulator must never claim verified real-device passes capability.
            return .authorizedFixtureOnly(
                label: "simulator-\(backend)",
                passesRootPath: lease.cardsRootURL.path,
                cardCount: cardCount,
                replaceableCardCount: replaceableCount
            )
        case .authorizedFixtureRoot(let label):
            return .authorizedFixtureOnly(
                label: label,
                passesRootPath: lease.cardsRootURL.path,
                cardCount: cardCount,
                replaceableCardCount: replaceableCount
            )
        }
    }

    private func isSystemRegenerated(
        cache: WalletCacheResource,
        runtimeState: WalletCardRuntimeState?,
        targetEntry: WalletBackupManifestEntry?
    ) -> Bool {
        guard cache.directoryExisted, cache.fileExisted, !cache.isInvalidationMarker else {
            return false
        }
        if let targetEntry, targetEntry.existed, targetEntry.sha256 == cache.sha256 {
            return false
        }
        guard let runtimeState else {
            return false
        }
        if let expectedOptional = runtimeState.expectedCacheDigests[cache.target.canonicalKey] {
            return expectedOptional != cache.sha256
        }
        return runtimeState.lastCacheInvalidatedAt != nil
    }

    private func liveCacheDigestMap(for card: WalletCard) -> [String: String?] {
        var map: [String: String?] = [:]
        for cache in card.cacheResources where cache.directoryExisted {
            map[cache.target.canonicalKey] = cache.sha256
        }
        return map
    }

    private func updateCardRuntimeState(
        card: WalletCard,
        committedVersionID: UUID,
        appliedAt: Date?,
        invalidatedCaches: Bool,
        displayRefreshState: WalletDisplayRefreshState,
        expectedCacheDigests: [String: String?]
    ) async throws {
        var state = (try? await cardStateStore.state(deviceID: card.identity.deviceID, cardID: card.id))
            ?? WalletCardRuntimeState(cardID: card.id, deviceID: card.identity.deviceID)
        state.appliedAt = appliedAt
        state.lastCommittedVersionID = committedVersionID
        if invalidatedCaches {
            state.lastCacheInvalidatedAt = Date()
            state.cacheRegeneratedAt = nil
        }
        state.displayRefreshState = displayRefreshState
        state.expectedCacheDigests = expectedCacheDigests
        try await cardStateStore.save(state)
    }

    private func artworkURL(cardID: String, fileName: String, cardsRoot: URL) -> URL {
        cardsRoot
            .appendingPathComponent("\(cardID).pkpass", isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    private func cacheLeafURL(cardID: String, target: WalletCacheTarget, cardsRoot: URL) -> URL {
        cardsRoot
            .appendingPathComponent("\(cardID)\(target.directoryKind.rawValue)", isDirectory: true)
            .appendingPathComponent(target.leaf.rawValue, isDirectory: false)
    }

    private func urlForJournalEntry(
        _ entry: WalletJournalEntryState,
        cardID: String,
        cardsRoot: URL
    ) throws -> URL {
        switch entry.kind {
        case .artwork:
            guard WalletArtworkRules.classify(fileName: entry.target) != nil else {
                throw WalletError.disallowedTargetPath(entry.target)
            }
            return artworkURL(cardID: cardID, fileName: entry.target, cardsRoot: cardsRoot)
        case .cache:
            guard let target = WalletCacheTarget.parse(canonicalKey: entry.target) else {
                throw WalletError.disallowedTargetPath(entry.target)
            }
            return cacheLeafURL(cardID: cardID, target: target, cardsRoot: cardsRoot)
        }
    }

    private func snapshotForJournalEntry(
        _ entry: WalletJournalEntryState,
        cardID: String,
        cardsRoot: URL
    ) async throws -> FileSnapshot {
        if entry.kind == .cache,
           let cacheTarget = WalletCacheTarget.parse(canonicalKey: entry.target) {
            let dirURL = cardsRoot.appendingPathComponent(
                "\(cardID)\(cacheTarget.directoryKind.rawValue)",
                isDirectory: true
            )
            let dirStat = try await fileAccess.statItem(at: dirURL, within: cardsRoot)
            guard dirStat.existed && dirStat.isDirectory && !dirStat.isSymbolicLink else {
                return .absent
            }
        }
        let url = try urlForJournalEntry(entry, cardID: cardID, cardsRoot: cardsRoot)
        guard let data = try await fileAccess.rereadRegularFileUncached(at: url, within: cardsRoot) else {
            return .absent
        }
        return FileSnapshot(
            existed: true,
            sha256: TextDiffEngine.sha256Hex(data),
            bytes: Int64(data.count)
        )
    }

    private func entryKey(_ kind: WalletBackupEntryKind, _ target: String) -> String {
        "\(kind.rawValue):\(target)"
    }

    private func reconstructApplyReceipt(from completedTask: TaskRecord) async throws -> WalletApplyReceipt? {
        guard let txID = completedTask.transactionID,
              let journal = try await journalStore.journal(id: txID),
              let committedVersionID = completedTask.resultVersionID
        else {
            return nil
        }
        let artworks = journal.entries.filter { $0.kind == .artwork }.map {
            WalletVerifiedFileResult(
                kind: .artwork,
                target: $0.target,
                existed: $0.afterExisted,
                sha256: $0.afterSHA256,
                bytes: $0.afterBytes,
                verifiedDimensions: $0.expectedDimensions
            )
        }
        let caches = journal.entries.filter { $0.kind == .cache }.map {
            WalletVerifiedFileResult(
                kind: .cache,
                target: $0.target,
                existed: $0.afterExisted,
                sha256: $0.afterSHA256,
                bytes: $0.afterBytes,
                verifiedDimensions: nil
            )
        }
        let presentCacheKeys = Set(caches.map(\.target))
        let missing = WalletCacheTarget.allTargets.filter { !presentCacheKeys.contains($0.canonicalKey) }
        return WalletApplyReceipt(
            taskID: completedTask.id,
            transactionID: journal.id,
            cardID: journal.cardIdentity.cardID,
            cardIdentity: journal.cardIdentity,
            backupVersionID: journal.backupVersionID,
            committedVersionID: committedVersionID,
            writtenArtworkFiles: artworks,
            invalidatedCacheFiles: caches,
            missingCacheTargets: missing,
            primaryArtworkDigest: artworks.first?.sha256 ?? "",
            isRealDevicePassesRoot: journal.isRealDevicePassesRoot,
            displayRefreshState: .writtenAwaitingWalletReopen
        )
    }

    private func reconstructRestoreReceipt(from completedTask: TaskRecord) async throws -> WalletRestoreReceipt? {
        guard let txID = completedTask.transactionID,
              let journal = try await journalStore.journal(id: txID),
              let committedVersionID = completedTask.resultVersionID,
              let restoredFrom = journal.restoredFromVersionID
        else {
            return nil
        }
        let artworks = journal.entries.filter { $0.kind == .artwork }.map {
            WalletVerifiedFileResult(
                kind: .artwork,
                target: $0.target,
                existed: $0.afterExisted,
                sha256: $0.afterSHA256,
                bytes: $0.afterBytes,
                verifiedDimensions: $0.expectedDimensions
            )
        }
        let caches = journal.entries.filter { $0.kind == .cache }.map {
            WalletVerifiedFileResult(
                kind: .cache,
                target: $0.target,
                existed: $0.afterExisted,
                sha256: $0.afterSHA256,
                bytes: $0.afterBytes,
                verifiedDimensions: nil
            )
        }
        return WalletRestoreReceipt(
            taskID: completedTask.id,
            transactionID: journal.id,
            cardID: journal.cardIdentity.cardID,
            cardIdentity: journal.cardIdentity,
            restoredFromVersionID: restoredFrom,
            preRestoreBackupVersionID: journal.backupVersionID,
            committedVersionID: committedVersionID,
            restoredArtworkFiles: artworks,
            restoredCacheFiles: caches,
            regeneratedCachesDetected: [],
            isRealDevicePassesRoot: journal.isRealDevicePassesRoot,
            displayRefreshState: .restoredAwaitingWalletReopen
        )
    }

    private func updateLinkedTask(
        taskID: UUID,
        state: TaskState,
        resultVersionID: UUID?,
        errorSummary: String?
    ) async {
        guard var task = try? await taskStore.task(id: taskID) else { return }
        let now = Date()
        task.state = state
        task.updatedAt = now
        if state.isTerminal {
            task.completedAt = now
        }
        if let resultVersionID {
            task.resultVersionID = resultVersionID
        }
        task.errorSummary = errorSummary
        task.isCancellable = false
        try? await taskStore.save(task)
    }
}
