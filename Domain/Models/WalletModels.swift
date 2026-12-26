// SPDX-License-Identifier: GPL-3.0-only
//
// WalletModels.swift
// Domain models for existing Apple Wallet pass enumeration, artwork inspection,
// backup manifests, transactional replacement/restoration, and mismatch guards.
//
// Upstream layout & format references (GPL-3.0-only):
// - Facet (https://github.com/huami1314/Facet, commit 9880db5aa71475079dbf92211567cc44ece6e1f0):
//   Sources/Core/CardStore.swift, Sources/Core/WalletCard.swift, Sources/Core/Skins.swift

import CryptoKit
import Foundation

// MARK: - Constants

public enum WalletCacheConstants {
    /// Default invalidation payload written to `.cache`/`.pkcache` leaf files so passd regenerates them.
    public static let invalidationMarkerData = Data("corrupted".utf8)
    public static let invalidationMarkerSHA256: String = {
        let digest = SHA256.hash(data: Data("corrupted".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }()
    public static let emptyFileSHA256: String = {
        let digest = SHA256.hash(data: Data())
        return digest.map { String(format: "%02x", $0) }.joined()
    }()
    public static let defaultRollingBackupLimit = 8
    public static let systemPassesCardsPath = "/private/var/mobile/Library/Passes/Cards"
    public static let systemPassesPath = "/private/var/mobile/Library/Passes"

    /// True when `path` names the real system Cards directory, accepting Apple's
    /// `/var` <-> `/private/var` alias. `URL.standardizedFileURL` folds
    /// `/private/var/...` down to `/var/...`, so a literal string comparison
    /// against `systemPassesCardsPath` rejects a genuine grant (observed on
    /// device: hotd0g granted Passes/Cards read-write, Wallet page still
    /// reported the directory was not opened).
    public static func isSystemPassesCardsPath(_ path: String) -> Bool {
        canonicalVarPath(path) == systemPassesCardsPath
    }

    static func canonicalVarPath(_ rawPath: String) -> String {
        var path = rawPath
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        if path == "/var" || path.hasPrefix("/var/") {
            return "/private" + path
        }
        return path
    }
}

// MARK: - Root Origin & Capability Honesty

public enum WalletRootOrigin: Codable, Sendable, Hashable {
    /// Real iOS system Passes directory accessed via a verified SystemAccess backend.
    case systemPassesRoot(backend: String)
    /// Caller-supplied authorized local directory (e.g. XCTest fixture or offline inspection).
    /// Must never be reported as a verified real-device Wallet replacement.
    case authorizedFixtureRoot(label: String)

    /// True ONLY when backed by a real iOS system Passes root on non-simulator hardware.
    public var isRealDevicePassesRoot: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        switch self {
        case .systemPassesRoot:
            return true
        case .authorizedFixtureRoot:
            return false
        }
        #endif
    }
}

public enum WalletUnavailabilityReason: Codable, Sendable, Hashable {
    case simulatorUnsupported
    case authorizationRequired(detail: String)
    case passesRootNotFound(path: String)
    case noCardsInstalled
    case permissionDenied(detail: String)
    case backendUnavailable(detail: String)
}

public enum WalletCapabilityState: Codable, Sendable, Hashable {
    case verifiedDevicePasses(
        backend: String,
        passesRootPath: String,
        cardCount: Int,
        replaceableCardCount: Int
    )
    case authorizedFixtureOnly(
        label: String,
        passesRootPath: String,
        cardCount: Int,
        replaceableCardCount: Int
    )
    case unavailable(reason: WalletUnavailabilityReason)

    /// Never true on Simulator, empty Wallet, or fixture-only directories.
    public var canClaimRealDeviceSupport: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        switch self {
        case .verifiedDevicePasses(_, _, _, let replaceableCardCount):
            return replaceableCardCount > 0
        case .authorizedFixtureOnly, .unavailable:
            return false
        }
        #endif
    }
}

// MARK: - Card Identity & Mismatch Guard

public struct WalletCardIdentity: Codable, Sendable, Hashable {
    public let deviceID: String
    /// Directory basename without `.pkpass`.
    public let cardID: String
    /// `passTypeIdentifier` from `pass.json`.
    public let passTypeIdentifier: String
    /// `serialNumber` from `pass.json`.
    public let serialNumber: String
    /// SHA-256 of raw `pass.json` bytes (immutable by Osmium).
    public let passJSONDigest: String
    /// SHA-256 of raw `.pkpass/manifest.json` bytes if present (immutable by Osmium).
    public let bundleManifestDigest: String?
    /// Observed filesystem directory inode/file identifier when scanned.
    public let directoryFileID: String?

    public init(
        deviceID: String,
        cardID: String,
        passTypeIdentifier: String,
        serialNumber: String,
        passJSONDigest: String,
        bundleManifestDigest: String? = nil,
        directoryFileID: String? = nil
    ) {
        self.deviceID = deviceID
        self.cardID = cardID
        self.passTypeIdentifier = passTypeIdentifier
        self.serialNumber = serialNumber
        self.passJSONDigest = passJSONDigest
        self.bundleManifestDigest = bundleManifestDigest
        self.directoryFileID = directoryFileID
    }

    /// Stable, deterministic identifier binding device, card directory, pass type, serial number,
    /// and immutable pass metadata hashes.
    public var stableInstanceID: String {
        let raw = [
            deviceID,
            cardID,
            passTypeIdentifier,
            serialNumber,
            passJSONDigest,
            bundleManifestDigest ?? "none"
        ].joined(separator: "|")
        let digest = SHA256.hash(data: Data(raw.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "wallet:\(deviceID):\(cardID):\(hex.prefix(16))"
    }

    public var assetID: String {
        "wallet:\(deviceID):\(cardID)"
    }

    /// Verifies that another identity refers to the exact same Wallet card instance.
    public func matchesCoreIdentity(_ other: WalletCardIdentity) -> Bool {
        deviceID == other.deviceID &&
        cardID == other.cardID &&
        passTypeIdentifier == other.passTypeIdentifier &&
        serialNumber == other.serialNumber &&
        passJSONDigest == other.passJSONDigest &&
        bundleManifestDigest == other.bundleManifestDigest
    }

    public func mismatchDescription(against other: WalletCardIdentity) -> String {
        var diffs: [String] = []
        if deviceID != other.deviceID {
            diffs.append("deviceID(\(deviceID) != \(other.deviceID))")
        }
        if cardID != other.cardID {
            diffs.append("cardID(\(cardID) != \(other.cardID))")
        }
        if passTypeIdentifier != other.passTypeIdentifier {
            diffs.append("passTypeIdentifier(\(passTypeIdentifier) != \(other.passTypeIdentifier))")
        }
        if serialNumber != other.serialNumber {
            diffs.append("serialNumber(\(serialNumber) != \(other.serialNumber))")
        }
        if passJSONDigest != other.passJSONDigest {
            diffs.append("passJSONDigest(\(passJSONDigest.prefix(12)) != \(other.passJSONDigest.prefix(12)))")
        }
        if bundleManifestDigest != other.bundleManifestDigest {
            diffs.append("bundleManifestDigest(\(bundleManifestDigest?.prefix(12) ?? "nil") != \(other.bundleManifestDigest?.prefix(12) ?? "nil"))")
        }
        return diffs.joined(separator: ", ")
    }
}

public extension Asset {
    static func walletCard(identity: WalletCardIdentity, generation: Int = 1) -> Asset {
        Asset(
            id: identity.assetID,
            deviceID: identity.deviceID,
            hostID: "passd",
            instanceID: identity.stableInstanceID,
            kind: .walletCard,
            logicalKey: identity.cardID,
            generation: generation
        )
    }
}

// MARK: - Artwork & Cache Resource Models

public enum WalletArtworkStem: String, Codable, Sendable, Hashable, CaseIterable {
    case cardBackgroundCombined
    case strip
    case background
    case diffuse

    public var selectionPriority: Int {
        switch self {
        case .cardBackgroundCombined: return 0
        case .strip: return 1
        case .background: return 2
        case .diffuse: return 3
        }
    }
}

public enum WalletArtworkFormat: String, Codable, Sendable, Hashable {
    case png
    case pdf
}

public enum WalletAssetScale: Int, Codable, Sendable, Hashable, CaseIterable {
    case scale1x = 1
    case scale2x = 2
    case scale3x = 3

    public var defaultPixelSize: WalletPixelSize {
        switch self {
        case .scale1x: return .standard1x
        case .scale2x: return .standard2x
        case .scale3x: return .standard3x
        }
    }
}

public struct WalletPixelSize: Codable, Sendable, Hashable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public static let standard3x = WalletPixelSize(width: 1536, height: 969)
    public static let standard2x = WalletPixelSize(width: 1024, height: 646)
    public static let standard1x = WalletPixelSize(width: 512, height: 323)

    public var isValid: Bool {
        width > 0 && height > 0
    }
}

public struct WalletArtworkDescriptor: Sendable, Hashable {
    public let fileName: String
    public let stem: WalletArtworkStem
    public let format: WalletArtworkFormat
    public let scale: WalletAssetScale

    public init(
        fileName: String,
        stem: WalletArtworkStem,
        format: WalletArtworkFormat,
        scale: WalletAssetScale
    ) {
        self.fileName = fileName
        self.stem = stem
        self.format = format
        self.scale = scale
    }
}

public enum WalletArtworkRules {
    /// Strict whitelist of replaceable Wallet card artwork filenames inside `<cardID>.pkpass`.
    /// Explicitly rejects `pass.json`, `manifest.json`, `signature`, `icon*`, `logo*`, `thumbnail*`,
    /// `footer*`, path separators, and unknown extensions.
    public static func classify(fileName: String) -> WalletArtworkDescriptor? {
        guard !fileName.isEmpty,
              !fileName.contains("/"),
              !fileName.contains("\\"),
              !fileName.contains("\0"),
              fileName != ".",
              fileName != "..",
              !fileName.hasPrefix(".")
        else {
            return nil
        }

        let lower = fileName.lowercased()
        let format: WalletArtworkFormat
        let withoutExt: String
        if lower.hasSuffix(".png") {
            format = .png
            withoutExt = String(lower.dropLast(4))
        } else if lower.hasSuffix(".pdf") {
            format = .pdf
            withoutExt = String(lower.dropLast(4))
        } else {
            return nil
        }

        let scale: WalletAssetScale
        let baseName: String
        if format == .pdf {
            guard !withoutExt.contains("@") else { return nil }
            scale = .scale3x
            baseName = withoutExt
        } else if withoutExt.hasSuffix("@3x") {
            scale = .scale3x
            baseName = String(withoutExt.dropLast(3))
        } else if withoutExt.hasSuffix("@2x") {
            scale = .scale2x
            baseName = String(withoutExt.dropLast(3))
        } else if withoutExt.hasSuffix("@1x") {
            scale = .scale1x
            baseName = String(withoutExt.dropLast(3))
        } else if withoutExt.contains("@") {
            return nil
        } else {
            scale = .scale1x
            baseName = withoutExt
        }

        let stem: WalletArtworkStem
        switch baseName {
        case "cardbackgroundcombined":
            stem = .cardBackgroundCombined
        case "strip":
            stem = .strip
        case "background":
            stem = .background
        case "diffuse":
            stem = .diffuse
        default:
            return nil
        }

        return WalletArtworkDescriptor(
            fileName: fileName,
            stem: stem,
            format: format,
            scale: scale
        )
    }

    public static func validateCardID(_ cardID: String) throws {
        let trimmed = cardID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == cardID,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0"),
              !trimmed.hasPrefix("."),
              trimmed != ".",
              trimmed != "..",
              !trimmed.hasSuffix(".pkpass")
        else {
            throw WalletError.invalidCardIdentifier(cardID)
        }
    }
}

public struct WalletArtworkResource: Codable, Sendable, Hashable, Identifiable {
    public var id: String { fileName }
    public let fileName: String
    public let stem: WalletArtworkStem
    public let format: WalletArtworkFormat
    public let scale: WalletAssetScale
    public let sha256: String
    public let bytes: Int64
    public let dimensions: WalletPixelSize?
    public let posixPermissions: UInt16?

    public init(
        fileName: String,
        stem: WalletArtworkStem,
        format: WalletArtworkFormat,
        scale: WalletAssetScale,
        sha256: String,
        bytes: Int64,
        dimensions: WalletPixelSize?,
        posixPermissions: UInt16? = nil
    ) {
        self.fileName = fileName
        self.stem = stem
        self.format = format
        self.scale = scale
        self.sha256 = sha256
        self.bytes = bytes
        self.dimensions = dimensions
        self.posixPermissions = posixPermissions
    }

    /// Target render size preserving original pixel/page dimensions when available.
    public var targetRenderSize: WalletPixelSize {
        if let dimensions, dimensions.isValid {
            return dimensions
        }
        return scale.defaultPixelSize
    }
}

public enum WalletCacheDirectoryKind: String, Codable, Sendable, Hashable, CaseIterable {
    case cache = ".cache"
    case pkcache = ".pkcache"
}

public enum WalletCacheLeaf: String, Codable, Sendable, Hashable, CaseIterable {
    case frontFace = "FrontFace"
    case preview = "Preview"
    case placeHolder = "PlaceHolder"
}

public struct WalletCacheTarget: Codable, Sendable, Hashable {
    public let directoryKind: WalletCacheDirectoryKind
    public let leaf: WalletCacheLeaf

    public init(directoryKind: WalletCacheDirectoryKind, leaf: WalletCacheLeaf) {
        self.directoryKind = directoryKind
        self.leaf = leaf
    }

    public var canonicalKey: String {
        "\(directoryKind.rawValue)|\(leaf.rawValue)"
    }

    public static func parse(canonicalKey: String) -> WalletCacheTarget? {
        let parts = canonicalKey.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let dirKind = WalletCacheDirectoryKind(rawValue: String(parts[0])),
              let leaf = WalletCacheLeaf(rawValue: String(parts[1]))
        else {
            return nil
        }
        return WalletCacheTarget(directoryKind: dirKind, leaf: leaf)
    }

    public static let allTargets: [WalletCacheTarget] = {
        var list: [WalletCacheTarget] = []
        for dir in WalletCacheDirectoryKind.allCases {
            for leaf in WalletCacheLeaf.allCases {
                list.append(WalletCacheTarget(directoryKind: dir, leaf: leaf))
            }
        }
        return list
    }()
}

public struct WalletCacheResource: Codable, Sendable, Hashable, Identifiable {
    public var id: String { target.canonicalKey }
    public let target: WalletCacheTarget
    public let directoryExisted: Bool
    public let fileExisted: Bool
    public let sha256: String?
    public let bytes: Int64
    public let posixPermissions: UInt16?

    public init(
        target: WalletCacheTarget,
        directoryExisted: Bool,
        fileExisted: Bool,
        sha256: String?,
        bytes: Int64,
        posixPermissions: UInt16? = nil
    ) {
        self.target = target
        self.directoryExisted = directoryExisted
        self.fileExisted = fileExisted
        self.sha256 = sha256
        self.bytes = bytes
        self.posixPermissions = posixPermissions
    }

    public var isInvalidationMarker: Bool {
        fileExisted && sha256 == WalletCacheConstants.invalidationMarkerSHA256
    }
}

// MARK: - Wallet Card Model & Scan Result

public enum WalletCardReplaceability: Codable, Sendable, Hashable {
    case replaceable(artworkCount: Int)
    case replaceableWithRealtimeWarning(artworkCount: Int, reason: String)
    case realtimeMetalOnly(reason: String)
    case noReplaceableArtwork

    public var isReplaceable: Bool {
        switch self {
        case .replaceable, .replaceableWithRealtimeWarning:
            return true
        case .realtimeMetalOnly, .noReplaceableArtwork:
            return false
        }
    }
}

public enum WalletDisplayRefreshState: String, Codable, Sendable, Hashable {
    case original
    case writtenAwaitingWalletReopen
    case cacheRegenerated
    case restoredAwaitingWalletReopen
    case blockedForRecovery
}

public struct WalletCard: Codable, Sendable, Hashable, Identifiable {
    public var id: String { identity.cardID }
    public let identity: WalletCardIdentity
    public let passDirectoryName: String
    public let organization: String
    public let title: String
    public let descriptionText: String
    public let network: String
    public let artworkResources: [WalletArtworkResource]
    public let cacheResources: [WalletCacheResource]
    public let primaryArtworkFileName: String?
    public let primaryArtworkDigest: String?
    public let baselineCompositeDigest: String
    public let replaceability: WalletCardReplaceability
    public let appliedAt: Date?
    public let cacheRegeneratedAt: Date?
    public let displayRefreshState: WalletDisplayRefreshState
    public let isBlockedForRecovery: Bool
    /// Last digits from pass.json payment info when present (never a
    /// full card number); nil when the pass does not publish them.
    public let tailDigits: String?
    /// Pass directory modification time — distinguishes duplicate
    /// cards; labelled honestly as an update time, not an add date.
    public let directoryModifiedAt: Date?

    public init(
        identity: WalletCardIdentity,
        passDirectoryName: String,
        organization: String,
        title: String,
        descriptionText: String,
        network: String,
        artworkResources: [WalletArtworkResource],
        cacheResources: [WalletCacheResource],
        primaryArtworkFileName: String?,
        primaryArtworkDigest: String?,
        baselineCompositeDigest: String,
        replaceability: WalletCardReplaceability,
        appliedAt: Date?,
        cacheRegeneratedAt: Date?,
        displayRefreshState: WalletDisplayRefreshState,
        isBlockedForRecovery: Bool,
        tailDigits: String? = nil,
        directoryModifiedAt: Date? = nil
    ) {
        self.identity = identity
        self.passDirectoryName = passDirectoryName
        self.organization = organization
        self.title = title
        self.descriptionText = descriptionText
        self.network = network
        self.artworkResources = artworkResources
        self.cacheResources = cacheResources
        self.primaryArtworkFileName = primaryArtworkFileName
        self.primaryArtworkDigest = primaryArtworkDigest
        self.baselineCompositeDigest = baselineCompositeDigest
        self.replaceability = replaceability
        self.appliedAt = appliedAt
        self.cacheRegeneratedAt = cacheRegeneratedAt
        self.displayRefreshState = displayRefreshState
        self.isBlockedForRecovery = isBlockedForRecovery
        self.tailDigits = tailDigits
        self.directoryModifiedAt = directoryModifiedAt
    }

    public var displayName: String {
        if !title.isEmpty { return title }
        if !descriptionText.isEmpty { return descriptionText }
        if !organization.isEmpty { return organization }
        return String(identity.cardID.suffix(6))
    }

    public var asset: Asset {
        Asset.walletCard(identity: identity)
    }

    public static func computeCompositeDigest(artworkResources: [WalletArtworkResource]) -> String {
        let canonical = artworkResources
            .sorted { $0.fileName < $1.fileName }
            .map { "\($0.fileName)|\($0.sha256)|\($0.bytes)" }
            .joined(separator: "\n")
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

public struct WalletScanIssue: Codable, Sendable, Hashable {
    public let cardID: String
    public let reason: String

    public init(cardID: String, reason: String) {
        self.cardID = cardID
        self.reason = reason
    }
}

public struct WalletScanResult: Sendable, Hashable {
    public let rootOrigin: WalletRootOrigin
    public let passesRootPath: String
    public let capability: WalletCapabilityState
    public let cards: [WalletCard]
    public let issues: [WalletScanIssue]
    public let scannedAt: Date

    public init(
        rootOrigin: WalletRootOrigin,
        passesRootPath: String,
        capability: WalletCapabilityState,
        cards: [WalletCard],
        issues: [WalletScanIssue],
        scannedAt: Date = Date()
    ) {
        self.rootOrigin = rootOrigin
        self.passesRootPath = passesRootPath
        self.capability = capability
        self.cards = cards
        self.issues = issues
        self.scannedAt = scannedAt
    }
}

// MARK: - Backup Manifest

public enum WalletBackupEntryKind: String, Codable, Sendable, Hashable {
    case artwork
    case cache
}

public struct WalletFileMetadata: Codable, Sendable, Hashable {
    public let format: WalletArtworkFormat?
    public let scale: WalletAssetScale?
    public let dimensions: WalletPixelSize?
    public let posixPermissions: UInt16?
    public let cacheDirectoryExisted: Bool?

    public init(
        format: WalletArtworkFormat? = nil,
        scale: WalletAssetScale? = nil,
        dimensions: WalletPixelSize? = nil,
        posixPermissions: UInt16? = nil,
        cacheDirectoryExisted: Bool? = nil
    ) {
        self.format = format
        self.scale = scale
        self.dimensions = dimensions
        self.posixPermissions = posixPermissions
        self.cacheDirectoryExisted = cacheDirectoryExisted
    }
}

public struct WalletBackupManifestEntry: Codable, Sendable, Hashable {
    public let kind: WalletBackupEntryKind
    /// Artwork filename (e.g. `cardBackgroundCombined@3x.png`) or cache key (e.g. `.pkcache|FrontFace`).
    public let target: String
    /// Distinguishes an absent file (`false`) from an existing 0-byte file (`true`, `size == 0`).
    public let existed: Bool
    /// Content-addressed blob digest in `BlobStoreProtocol`, nil when `existed == false`.
    public let storage: String?
    public let size: Int64
    public let sha256: String?
    public let metadata: WalletFileMetadata

    public init(
        kind: WalletBackupEntryKind,
        target: String,
        existed: Bool,
        storage: String?,
        size: Int64,
        sha256: String?,
        metadata: WalletFileMetadata
    ) {
        self.kind = kind
        self.target = target
        self.existed = existed
        self.storage = storage
        self.size = size
        self.sha256 = sha256
        self.metadata = metadata
    }
}

public struct WalletBackupManifest: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID { versionID }
    public let schema: Int
    public let deviceRef: String
    public let cardID: String
    public let cardName: String
    public let cardIdentity: WalletCardIdentity
    public let versionID: UUID
    public let parentVersionID: UUID?
    public let createdAt: Date
    public let direction: VersionDirection
    public let baseDigest: String
    public let taskID: UUID
    public let pinnedOriginal: Bool
    public let entries: [WalletBackupManifestEntry]
    public let note: String?

    public init(
        schema: Int = 1,
        deviceRef: String,
        cardID: String,
        cardName: String,
        cardIdentity: WalletCardIdentity,
        versionID: UUID = UUID(),
        parentVersionID: UUID? = nil,
        createdAt: Date = Date(),
        direction: VersionDirection,
        baseDigest: String,
        taskID: UUID,
        pinnedOriginal: Bool,
        entries: [WalletBackupManifestEntry],
        note: String? = nil
    ) {
        self.schema = schema
        self.deviceRef = deviceRef
        self.cardID = cardID
        self.cardName = cardName
        self.cardIdentity = cardIdentity
        self.versionID = versionID
        self.parentVersionID = parentVersionID
        self.createdAt = createdAt
        self.direction = direction
        self.baseDigest = baseDigest
        self.taskID = taskID
        self.pinnedOriginal = pinnedOriginal
        self.entries = entries
        self.note = note
    }

    public var artworkEntries: [WalletBackupManifestEntry] {
        entries.filter { $0.kind == .artwork }
    }

    public var cacheEntries: [WalletBackupManifestEntry] {
        entries.filter { $0.kind == .cache }
    }
}

// MARK: - Multi-File Per-Card Transaction Journal

public enum WalletTransactionOperationKind: String, Codable, Sendable, Hashable {
    case replaceArtwork
    case restoreVersion
}

public enum WalletTransactionSubStage: String, Codable, Sendable, Hashable {
    case backupPublished
    case writingArtwork
    case invalidatingCache
    case restoringCache
    case verifyingReread
    case finalized
    case rollingBackCache
    case rollingBackArtwork
}

public struct WalletJournalEntryState: Codable, Sendable, Hashable {
    public let kind: WalletBackupEntryKind
    public let target: String
    public let beforeDirectoryExisted: Bool
    public let beforeExisted: Bool
    public let beforeSHA256: String?
    public let beforeBytes: Int64
    public let beforePermissions: UInt16?
    public let afterExisted: Bool
    public let afterSHA256: String?
    public let afterBytes: Int64
    public let expectedDimensions: WalletPixelSize?

    public init(
        kind: WalletBackupEntryKind,
        target: String,
        beforeDirectoryExisted: Bool,
        beforeExisted: Bool,
        beforeSHA256: String?,
        beforeBytes: Int64,
        beforePermissions: UInt16?,
        afterExisted: Bool,
        afterSHA256: String?,
        afterBytes: Int64,
        expectedDimensions: WalletPixelSize?
    ) {
        self.kind = kind
        self.target = target
        self.beforeDirectoryExisted = beforeDirectoryExisted
        self.beforeExisted = beforeExisted
        self.beforeSHA256 = beforeSHA256
        self.beforeBytes = beforeBytes
        self.beforePermissions = beforePermissions
        self.afterExisted = afterExisted
        self.afterSHA256 = afterSHA256
        self.afterBytes = afterBytes
        self.expectedDimensions = expectedDimensions
    }

    public func matchesBefore(_ snapshot: FileSnapshot) -> Bool {
        snapshot.existed == beforeExisted && snapshot.sha256 == beforeSHA256 && snapshot.bytes == beforeBytes
    }

    public func matchesAfter(_ snapshot: FileSnapshot) -> Bool {
        snapshot.existed == afterExisted && snapshot.sha256 == afterSHA256 && snapshot.bytes == afterBytes
    }
}

public struct WalletTransactionJournal: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public let taskID: UUID
    public let parentTaskID: UUID?
    public let operationKind: WalletTransactionOperationKind
    public let assetID: String
    public let cardIdentity: WalletCardIdentity
    public var phase: TransactionPhase
    public var subStage: WalletTransactionSubStage
    public let backupVersionID: UUID
    public let restoredFromVersionID: UUID?
    public let isRealDevicePassesRoot: Bool
    public let entries: [WalletJournalEntryState]
    public var writtenTargets: [String]
    public var needsManualResolution: Bool
    public var recoveryDiagnosis: RecoveryDiagnosis?
    public var observedSummaryAtRecovery: String?
    public var errorMessage: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        taskID: UUID,
        parentTaskID: UUID? = nil,
        operationKind: WalletTransactionOperationKind,
        assetID: String,
        cardIdentity: WalletCardIdentity,
        phase: TransactionPhase,
        subStage: WalletTransactionSubStage,
        backupVersionID: UUID,
        restoredFromVersionID: UUID? = nil,
        isRealDevicePassesRoot: Bool = false,
        entries: [WalletJournalEntryState],
        writtenTargets: [String] = [],
        needsManualResolution: Bool = false,
        recoveryDiagnosis: RecoveryDiagnosis? = nil,
        observedSummaryAtRecovery: String? = nil,
        errorMessage: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.taskID = taskID
        self.parentTaskID = parentTaskID
        self.operationKind = operationKind
        self.assetID = assetID
        self.cardIdentity = cardIdentity
        self.phase = phase
        self.subStage = subStage
        self.backupVersionID = backupVersionID
        self.restoredFromVersionID = restoredFromVersionID
        self.isRealDevicePassesRoot = isRealDevicePassesRoot
        self.entries = entries
        self.writtenTargets = writtenTargets
        self.needsManualResolution = needsManualResolution
        self.recoveryDiagnosis = recoveryDiagnosis
        self.observedSummaryAtRecovery = observedSummaryAtRecovery
        self.errorMessage = errorMessage
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct WalletRecoveryReport: Sendable, Hashable {
    public let scannedCount: Int
    public let autoCompletedIDs: [UUID]
    public let autoRolledBackIDs: [UUID]
    public let blockedForManualResolution: [WalletTransactionJournal]

    public init(
        scannedCount: Int,
        autoCompletedIDs: [UUID],
        autoRolledBackIDs: [UUID],
        blockedForManualResolution: [WalletTransactionJournal]
    ) {
        self.scannedCount = scannedCount
        self.autoCompletedIDs = autoCompletedIDs
        self.autoRolledBackIDs = autoRolledBackIDs
        self.blockedForManualResolution = blockedForManualResolution
    }

    public static let empty = WalletRecoveryReport(
        scannedCount: 0,
        autoCompletedIDs: [],
        autoRolledBackIDs: [],
        blockedForManualResolution: []
    )
}

// MARK: - Cache Inspection & Requests / Receipts

public struct WalletCacheInspection: Sendable, Hashable {
    public let cardID: String
    public let inspectedAt: Date
    public let displayRefreshState: WalletDisplayRefreshState
    public let regeneratedEntries: [WalletCacheResource]
    public let invalidatedEntries: [WalletCacheResource]
    public let absentEntries: [WalletCacheResource]

    public init(
        cardID: String,
        inspectedAt: Date = Date(),
        displayRefreshState: WalletDisplayRefreshState,
        regeneratedEntries: [WalletCacheResource],
        invalidatedEntries: [WalletCacheResource],
        absentEntries: [WalletCacheResource]
    ) {
        self.cardID = cardID
        self.inspectedAt = inspectedAt
        self.displayRefreshState = displayRefreshState
        self.regeneratedEntries = regeneratedEntries
        self.invalidatedEntries = invalidatedEntries
        self.absentEntries = absentEntries
    }

    public var hasRegeneratedCaches: Bool {
        !regeneratedEntries.isEmpty
    }
}

public enum WalletCacheConflictPolicy: String, Codable, Sendable, Hashable {
    /// Refuse to overwrite caches that passd regenerated until explicitly reviewed by caller.
    case requireReviewOnRegeneratedCache
    /// Back up regenerated caches first, then restore original backed-up cache state (or remove if originally absent).
    case backupAndRestoreOriginal
    /// Back up current caches first, then write invalidation marker so Wallet regenerates from restored artwork.
    case backupAndInvalidateCache
}

public struct WalletReplaceRequest: Sendable, Hashable {
    public let idempotencyKey: String
    public let expectedCard: WalletCard
    public let sourceImageData: Data
    public let enforceBaselineMatch: Bool
    public let note: String?

    public init(
        idempotencyKey: String = UUID().uuidString,
        expectedCard: WalletCard,
        sourceImageData: Data,
        enforceBaselineMatch: Bool = true,
        note: String? = nil
    ) {
        self.idempotencyKey = idempotencyKey
        self.expectedCard = expectedCard
        self.sourceImageData = sourceImageData
        self.enforceBaselineMatch = enforceBaselineMatch
        self.note = note
    }
}

public struct WalletRestoreRequest: Sendable, Hashable {
    public let idempotencyKey: String
    public let expectedCard: WalletCard
    public let targetVersionID: UUID
    public let cacheConflictPolicy: WalletCacheConflictPolicy
    public let note: String?

    public init(
        idempotencyKey: String = UUID().uuidString,
        expectedCard: WalletCard,
        targetVersionID: UUID,
        cacheConflictPolicy: WalletCacheConflictPolicy = .requireReviewOnRegeneratedCache,
        note: String? = nil
    ) {
        self.idempotencyKey = idempotencyKey
        self.expectedCard = expectedCard
        self.targetVersionID = targetVersionID
        self.cacheConflictPolicy = cacheConflictPolicy
        self.note = note
    }
}

public struct WalletVerifiedFileResult: Codable, Sendable, Hashable {
    public let kind: WalletBackupEntryKind
    public let target: String
    public let existed: Bool
    public let sha256: String?
    public let bytes: Int64
    public let verifiedDimensions: WalletPixelSize?

    public init(
        kind: WalletBackupEntryKind,
        target: String,
        existed: Bool,
        sha256: String?,
        bytes: Int64,
        verifiedDimensions: WalletPixelSize?
    ) {
        self.kind = kind
        self.target = target
        self.existed = existed
        self.sha256 = sha256
        self.bytes = bytes
        self.verifiedDimensions = verifiedDimensions
    }
}

public struct WalletApplyReceipt: Sendable, Hashable {
    public let taskID: UUID
    public let transactionID: UUID
    public let cardID: String
    public let cardIdentity: WalletCardIdentity
    public let backupVersionID: UUID
    public let committedVersionID: UUID
    public let writtenArtworkFiles: [WalletVerifiedFileResult]
    public let invalidatedCacheFiles: [WalletVerifiedFileResult]
    public let missingCacheTargets: [WalletCacheTarget]
    public let primaryArtworkDigest: String
    public let isRealDevicePassesRoot: Bool
    public let displayRefreshState: WalletDisplayRefreshState

    public init(
        taskID: UUID,
        transactionID: UUID,
        cardID: String,
        cardIdentity: WalletCardIdentity,
        backupVersionID: UUID,
        committedVersionID: UUID,
        writtenArtworkFiles: [WalletVerifiedFileResult],
        invalidatedCacheFiles: [WalletVerifiedFileResult],
        missingCacheTargets: [WalletCacheTarget],
        primaryArtworkDigest: String,
        isRealDevicePassesRoot: Bool,
        displayRefreshState: WalletDisplayRefreshState
    ) {
        self.taskID = taskID
        self.transactionID = transactionID
        self.cardID = cardID
        self.cardIdentity = cardIdentity
        self.backupVersionID = backupVersionID
        self.committedVersionID = committedVersionID
        self.writtenArtworkFiles = writtenArtworkFiles
        self.invalidatedCacheFiles = invalidatedCacheFiles
        self.missingCacheTargets = missingCacheTargets
        self.primaryArtworkDigest = primaryArtworkDigest
        self.isRealDevicePassesRoot = isRealDevicePassesRoot
        self.displayRefreshState = displayRefreshState
    }
}

public struct WalletRestoreReceipt: Sendable, Hashable {
    public let taskID: UUID
    public let transactionID: UUID
    public let cardID: String
    public let cardIdentity: WalletCardIdentity
    public let restoredFromVersionID: UUID
    public let preRestoreBackupVersionID: UUID
    public let committedVersionID: UUID
    public let restoredArtworkFiles: [WalletVerifiedFileResult]
    public let restoredCacheFiles: [WalletVerifiedFileResult]
    public let regeneratedCachesDetected: [WalletCacheResource]
    public let isRealDevicePassesRoot: Bool
    public let displayRefreshState: WalletDisplayRefreshState

    public init(
        taskID: UUID,
        transactionID: UUID,
        cardID: String,
        cardIdentity: WalletCardIdentity,
        restoredFromVersionID: UUID,
        preRestoreBackupVersionID: UUID,
        committedVersionID: UUID,
        restoredArtworkFiles: [WalletVerifiedFileResult],
        restoredCacheFiles: [WalletVerifiedFileResult],
        regeneratedCachesDetected: [WalletCacheResource],
        isRealDevicePassesRoot: Bool,
        displayRefreshState: WalletDisplayRefreshState
    ) {
        self.taskID = taskID
        self.transactionID = transactionID
        self.cardID = cardID
        self.cardIdentity = cardIdentity
        self.restoredFromVersionID = restoredFromVersionID
        self.preRestoreBackupVersionID = preRestoreBackupVersionID
        self.committedVersionID = committedVersionID
        self.restoredArtworkFiles = restoredArtworkFiles
        self.restoredCacheFiles = restoredCacheFiles
        self.regeneratedCachesDetected = regeneratedCachesDetected
        self.isRealDevicePassesRoot = isRealDevicePassesRoot
        self.displayRefreshState = displayRefreshState
    }
}

public enum WalletBatchReplaceItemResult: Sendable, Hashable {
    case succeeded(WalletApplyReceipt)
    case failed(cardID: String, errorDescription: String)
    case skipped(cardID: String, reason: String)
}

public struct WalletBatchReplaceReport: Sendable, Hashable {
    public let parentTaskID: UUID
    public let results: [WalletBatchReplaceItemResult]
    public let stoppedEarlyOnFailure: Bool

    public init(
        parentTaskID: UUID,
        results: [WalletBatchReplaceItemResult],
        stoppedEarlyOnFailure: Bool
    ) {
        self.parentTaskID = parentTaskID
        self.results = results
        self.stoppedEarlyOnFailure = stoppedEarlyOnFailure
    }

    public var succeededReceipts: [WalletApplyReceipt] {
        results.compactMap { item in
            if case .succeeded(let receipt) = item { return receipt }
            return nil
        }
    }
}

// MARK: - Wallet Errors

public enum WalletError: Error, Sendable, Equatable, LocalizedError {
    case capabilityUnavailable(WalletUnavailabilityReason)
    case cardNotFound(cardID: String)
    case invalidCardIdentifier(String)
    case invalidPassBundle(cardID: String, reason: String)
    case noReplaceableArtwork(cardID: String, isRealtimeMetal: Bool)
    case cardIdentityMismatch(expectedCardID: String, actualCardID: String, reason: String)
    case baselineMismatch(cardID: String, expectedDigest: String, actualDigest: String)
    case disallowedTargetPath(String)
    case nonRegularFileDetected(path: String)
    case pathOutsideAuthorizedRoot(path: String)
    case imageDecodeFailed(String)
    case artworkRenderFailed(fileName: String, reason: String)
    case backupManifestNotFound(cardID: String, versionID: UUID)
    case backupManifestInvalid(reason: String)
    case backupBlobCorrupted(target: String, expectedSHA256: String, actualSHA256: String?)
    case regeneratedCacheRequiresReview(cardID: String, entries: [WalletCacheResource])
    case rereadVerificationFailed(target: String, reason: String)
    case cardBlockedForRecovery(cardID: String, transactionID: UUID)
    case transactionNotFound(UUID)
    case transactionNotBlocked(UUID)
    case rollbackFailed(cardID: String, originalError: String, rollbackError: String)
    case ioFailed(String)

    public var errorDescription: String? {
        // Stage 19: descriptions reach the screen (issues/alerts);
        // never carry a full cardID or full path, suffix only.
        func shortID(_ id: String) -> String { "\u{2026}\(id.suffix(6))" }
        func shortPath(_ path: String) -> String {
            (path as NSString).lastPathComponent
        }
        switch self {
        case .capabilityUnavailable(let reason):
            return "Wallet access unavailable: \(reason)"
        case .cardNotFound(let cardID):
            return "Wallet card not found: \(shortID(cardID))"
        case .invalidCardIdentifier(let cardID):
            return "Invalid Wallet card identifier: \(shortID(cardID))"
        case .invalidPassBundle(let cardID, let reason):
            return "Invalid Wallet pass bundle \(shortID(cardID)): \(reason)"
        case .noReplaceableArtwork(let cardID, let isRealtimeMetal):
            if isRealtimeMetal {
                return "Wallet card \(shortID(cardID)) renders in real time with Metal and has no static replaceable artwork."
            }
            return "Wallet card \(shortID(cardID)) has no replaceable card face artwork files."
        case .cardIdentityMismatch(let expected, let actual, let reason):
            return "Wallet card identity mismatch (expected \(shortID(expected)), actual \(shortID(actual))): \(reason)"
        case .baselineMismatch(let cardID, let expected, let actual):
            return "Wallet card \(shortID(cardID)) changed on disk (expected \(expected.prefix(12)), actual \(actual.prefix(12)))."
        case .disallowedTargetPath(let path):
            return "Target path is outside the Wallet artwork/cache whitelist: \(shortPath(path))"
        case .nonRegularFileDetected(let path):
            return "Refused non-regular file or symbolic link at \(shortPath(path))"
        case .pathOutsideAuthorizedRoot(let path):
            return "Target path escapes authorized Passes root: \(shortPath(path))"
        case .imageDecodeFailed(let reason):
            return "Failed to decode source artwork image: \(reason)"
        case .artworkRenderFailed(let fileName, let reason):
            return "Failed to render \(fileName): \(reason)"
        case .backupManifestNotFound(let cardID, let versionID):
            return "Backup manifest not found for card \(shortID(cardID)) version \(versionID.uuidString)"
        case .backupManifestInvalid(let reason):
            return "Invalid Wallet backup manifest: \(reason)"
        case .backupBlobCorrupted(let target, let expected, let actual):
            return "Backup blob integrity failed for \(target) (expected \(expected.prefix(12)), actual \(actual?.prefix(12) ?? "missing"))"
        case .regeneratedCacheRequiresReview(let cardID, let entries):
            return "Wallet card \(shortID(cardID)) has \(entries.count) system-regenerated cache file(s) requiring review before overwrite."
        case .rereadVerificationFailed(let target, let reason):
            return "Post-write independent reread verification failed for \(target): \(reason)"
        case .cardBlockedForRecovery(let cardID, let txID):
            return "Wallet card \(shortID(cardID)) is locked pending manual recovery of transaction \(txID.uuidString)."
        case .transactionNotFound(let id):
            return "Wallet transaction journal not found: \(id.uuidString)"
        case .transactionNotBlocked(let id):
            return "Wallet transaction \(id.uuidString) does not require manual recovery."
        case .rollbackFailed(let cardID, let original, let rollback):
            return "Wallet card \(shortID(cardID)) write failed (\(original)) and rollback failed (\(rollback)); manual recovery required."
        case .ioFailed(let detail):
            return "Wallet I/O failed: \(detail)"
        }
    }
}
