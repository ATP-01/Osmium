// SPDX-License-Identifier: GPL-3.0-only
//
// WalletProtocols.swift
// Narrow SystemAccess bridge protocol, file-access adapter, artwork codec,
// persistence ports, and WalletStore protocol.

import Foundation

// MARK: - Narrow SystemAccess Bridge Protocol

/// Lease returned by a SystemAccess adapter or caller-supplied authorized directory provider.
/// Callers can bridge real iOS SystemAccess backends (`hotd0g`, `worse_query`, direct entitlement)
/// to this narrow protocol without duplicating SystemAccess internals in the Wallet core.
public struct WalletAuthorizedRootLease: Sendable, Hashable {
    public let id: UUID
    /// Resolved `Cards` directory containing `*.pkpass`, `*.cache`, and `*.pkcache`.
    public let cardsRootURL: URL
    /// Parent `Passes` directory (or same as `cardsRootURL` when no `Passes/Cards` nesting exists).
    public let passesRootURL: URL
    public let origin: WalletRootOrigin
    public let deviceID: String
    public let acquiredAt: Date

    public init(
        id: UUID = UUID(),
        cardsRootURL: URL,
        passesRootURL: URL? = nil,
        origin: WalletRootOrigin,
        deviceID: String = "local-device",
        acquiredAt: Date = Date()
    ) {
        self.id = id
        self.cardsRootURL = cardsRootURL.standardizedFileURL
        self.passesRootURL = (passesRootURL ?? cardsRootURL.deletingLastPathComponent()).standardizedFileURL
        self.origin = origin
        self.deviceID = deviceID
        self.acquiredAt = acquiredAt
    }
}

public protocol WalletPassesRootAccess: Sendable {
    func acquireCardsRoot(forWrite: Bool) async throws -> WalletAuthorizedRootLease
    func releaseCardsRoot(_ lease: WalletAuthorizedRootLease) async
}

// MARK: - Low-Level Authorized File Access Adapter

public struct WalletFileStat: Sendable, Hashable {
    public let existed: Bool
    public let isRegularFile: Bool
    public let isDirectory: Bool
    public let isSymbolicLink: Bool
    public let size: Int64
    public let posixPermissions: UInt16?
    public let fileID: String?
    public let modificationDate: Date?

    public init(
        existed: Bool,
        isRegularFile: Bool,
        isDirectory: Bool,
        isSymbolicLink: Bool,
        size: Int64,
        posixPermissions: UInt16?,
        fileID: String?,
        modificationDate: Date? = nil
    ) {
        self.existed = existed
        self.isRegularFile = isRegularFile
        self.isDirectory = isDirectory
        self.isSymbolicLink = isSymbolicLink
        self.size = size
        self.posixPermissions = posixPermissions
        self.fileID = fileID
        self.modificationDate = modificationDate
    }

    public static let absent = WalletFileStat(
        existed: false,
        isRegularFile: false,
        isDirectory: false,
        isSymbolicLink: false,
        size: 0,
        posixPermissions: nil,
        fileID: nil
    )
}

/// Abstracts filesystem operations inside an authorized Wallet Cards root so production I/O
/// enforces `lstat` / `O_NOFOLLOW` / root-boundary checks and tests can inject faults cleanly.
public protocol WalletFileAccessAdapter: Sendable {
    func listDirectoryNames(at directoryURL: URL, within rootURL: URL) async throws -> [String]
    func statItem(at url: URL, within rootURL: URL) async throws -> WalletFileStat
    func readRegularFile(at url: URL, within rootURL: URL) async throws -> Data?
    /// Bounded read: nil when the file exceeds `maxBytes`.
    /// Production adapter never loads more than the cap; the
    /// default implementation below is a correctness fallback
    /// only (loads, then checks) for simple conformers.
    func readRegularFile(at url: URL, within rootURL: URL, maxBytes: Int) async throws -> Data?
    /// Independent uncached reread (distinct open handle) used after writes and restores.
    func rereadRegularFileUncached(at url: URL, within rootURL: URL) async throws -> Data?
    func writeRegularFileAtomically(
        data: Data,
        to url: URL,
        within rootURL: URL,
        permissions: UInt16?
    ) async throws
    func removeRegularFileIfPresent(at url: URL, within rootURL: URL) async throws
}

public extension WalletFileAccessAdapter {
    func readRegularFile(at url: URL, within rootURL: URL, maxBytes: Int) async throws -> Data? {
        guard let data = try await readRegularFile(at: url, within: rootURL),
              data.count <= maxBytes else { return nil }
        return data
    }
}

// MARK: - Artwork Codec Port

public protocol WalletArtworkCodecProtocol: Sendable {
    /// Returns decoded pixel dimensions for PNG or mediaBox point dimensions for PDF.
    func inspectDimensions(data: Data, format: WalletArtworkFormat) throws -> WalletPixelSize
    /// Validates that `sourceImageData` is a decodable image (PNG/JPEG/HEIC/PDF).
    func validateSourceImage(_ sourceImageData: Data) throws -> WalletPixelSize
    /// Renders replacement bytes matching exact format (`.png` or `.pdf`) and target dimensions.
    func renderReplacement(
        sourceImageData: Data,
        format: WalletArtworkFormat,
        targetSize: WalletPixelSize
    ) throws -> Data
    /// Renders a downsampled PNG thumbnail for card list/detail presentation.
    func renderThumbnail(artworkData: Data, format: WalletArtworkFormat, maxDimension: Int) -> Data?
}

// MARK: - Persistence Ports

public struct WalletCardRuntimeState: Codable, Sendable, Hashable {
    public let cardID: String
    public let deviceID: String
    public var appliedAt: Date?
    public var lastCommittedVersionID: UUID?
    public var lastCacheInvalidatedAt: Date?
    public var cacheRegeneratedAt: Date?
    public var displayRefreshState: WalletDisplayRefreshState
    /// Canonical cache key (`".cache|FrontFace"`) -> expected SHA-256 recorded at last commit/restore.
    public var expectedCacheDigests: [String: String?]

    public init(
        cardID: String,
        deviceID: String,
        appliedAt: Date? = nil,
        lastCommittedVersionID: UUID? = nil,
        lastCacheInvalidatedAt: Date? = nil,
        cacheRegeneratedAt: Date? = nil,
        displayRefreshState: WalletDisplayRefreshState = .original,
        expectedCacheDigests: [String: String?] = [:]
    ) {
        self.cardID = cardID
        self.deviceID = deviceID
        self.appliedAt = appliedAt
        self.lastCommittedVersionID = lastCommittedVersionID
        self.lastCacheInvalidatedAt = lastCacheInvalidatedAt
        self.cacheRegeneratedAt = cacheRegeneratedAt
        self.displayRefreshState = displayRefreshState
        self.expectedCacheDigests = expectedCacheDigests
    }
}

public protocol WalletBackupStoreProtocol: Sendable {
    func saveManifest(_ manifest: WalletBackupManifest) async throws
    func manifest(cardID: String, versionID: UUID) async throws -> WalletBackupManifest?
    func manifests(forCardID cardID: String) async throws -> [WalletBackupManifest]
    func originalManifest(forCardID cardID: String) async throws -> WalletBackupManifest?
    func pruneRollingBackups(
        forCardID cardID: String,
        keepRolling: Int,
        protectedVersionIDs: Set<UUID>
    ) async throws
}

public protocol WalletJournalStoreProtocol: Sendable {
    func save(_ journal: WalletTransactionJournal) async throws
    func journal(id: UUID) async throws -> WalletTransactionJournal?
    func allJournals() async throws -> [WalletTransactionJournal]
    func incompleteJournals() async throws -> [WalletTransactionJournal]
    func blockedJournals() async throws -> [WalletTransactionJournal]
    func blockedJournal(forCardID cardID: String) async throws -> WalletTransactionJournal?
    func protectedBackupVersionIDs(forCardID cardID: String) async throws -> Set<UUID>
}

public protocol WalletCardStateStoreProtocol: Sendable {
    func state(deviceID: String, cardID: String) async throws -> WalletCardRuntimeState?
    func save(_ state: WalletCardRuntimeState) async throws
    func allStates(deviceID: String) async throws -> [String: WalletCardRuntimeState]
}

// MARK: - WalletStore Engine Protocol

/// Batch thumbnail outcome: per-card absence is honest placeholder,
/// but a whole-batch failure (lease/acquire) must be distinguishable
/// from genuinely missing artwork (stage 13).
public struct WalletThumbnailBatch: Sendable {
    public var thumbnails: [String: Data] = [:]
    public var failureMessage: String?
    public init(thumbnails: [String: Data] = [:], failureMessage: String? = nil) {
        self.thumbnails = thumbnails
        self.failureMessage = failureMessage
    }
}

public protocol WalletStoreProtocol: Sendable {
    func probeCapability() async -> WalletCapabilityState
    func scanCards() async throws -> WalletScanResult
    func readCard(cardID: String) async throws -> WalletCard
    func readArtworkData(cardID: String, fileName: String) async throws -> Data
    /// Batch primary-artwork thumbnails for list display, keyed by card
    /// ID. One root lease for the whole batch (never a per-row
    /// acquire); cards whose artwork is missing, changed mid-read, or
    /// undecodable are simply absent so the UI shows an honest
    /// placeholder instead of a stale or fake face.
    func readPrimaryArtworkThumbnails(for cards: [WalletCard], maxDimension: Int) async -> WalletThumbnailBatch
    func inspectCacheRegeneration(for card: WalletCard) async throws -> WalletCacheInspection
    func replaceCardArtwork(_ request: WalletReplaceRequest) async throws -> WalletApplyReceipt
    func replaceCardsBatch(
        _ requests: [WalletReplaceRequest],
        stopOnFailure: Bool
    ) async throws -> WalletBatchReplaceReport
    func backups(forCardID cardID: String) async throws -> [WalletBackupManifest]
    func originalBackup(forCardID cardID: String) async throws -> WalletBackupManifest?
    func restoreCard(_ request: WalletRestoreRequest) async throws -> WalletRestoreReceipt
    func restoreOriginalCard(
        expectedCard: WalletCard,
        cacheConflictPolicy: WalletCacheConflictPolicy,
        idempotencyKey: String
    ) async throws -> WalletRestoreReceipt
    func scanAndRecoverInterruptedTransactions() async throws -> WalletRecoveryReport
    func resolveBlockedTransaction(
        transactionID: UUID,
        choice: ManualRecoveryChoice
    ) async throws -> WalletTransactionJournal
}

public extension WalletStoreProtocol {
    func readPrimaryArtworkThumbnails(for cards: [WalletCard], maxDimension: Int) async -> WalletThumbnailBatch {
        WalletThumbnailBatch()
    }
}
