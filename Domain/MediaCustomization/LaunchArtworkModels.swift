// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public typealias LaunchArtworkApp = MediaTargetApp

public struct LaunchArtworkSlotInfo: Sendable, Hashable, Codable {
    public let name: String
    public let width: Int
    public let height: Int
    public let byteCount: Int
    public let sha256: String
    public let hasBackup: Bool
    public let isModified: Bool

    public init(
        name: String,
        width: Int,
        height: Int,
        byteCount: Int,
        sha256: String,
        hasBackup: Bool,
        isModified: Bool
    ) {
        self.name = name
        self.width = width
        self.height = height
        self.byteCount = byteCount
        self.sha256 = sha256
        self.hasBackup = hasBackup
        self.isModified = isModified
    }
}

public struct LaunchArtworkState: Sendable, Hashable {
    public let count: Int
    public let canRestore: Bool
    public let preview: Data?
    public let width: Int
    public let height: Int
    public let slots: [LaunchArtworkSlotInfo]

    public init(
        count: Int,
        canRestore: Bool,
        preview: Data?,
        width: Int,
        height: Int,
        slots: [LaunchArtworkSlotInfo] = []
    ) {
        self.count = count
        self.canRestore = canRestore
        self.preview = preview
        self.width = width
        self.height = height
        self.slots = slots
    }
}

public struct LaunchArtworkCommitResult: Sendable, Hashable {
    public let updatedSlotCount: Int
    public let slotNames: [String]
    public let receipt: MediaTransactionReceipt

    public init(
        updatedSlotCount: Int,
        slotNames: [String],
        receipt: MediaTransactionReceipt
    ) {
        self.updatedSlotCount = updatedSlotCount
        self.slotNames = slotNames
        self.receipt = receipt
    }
}

public struct LaunchArtworkCandidate: Sendable, Codable, Hashable {
    public var app: LaunchArtworkApp
    public let generation: String
    public let container: String?
    public var installed: Bool

    public init(
        app: LaunchArtworkApp,
        generation: String,
        container: String?,
        installed: Bool = true
    ) {
        self.app = app
        self.generation = generation
        self.container = container
        self.installed = installed
    }
}

public struct LaunchArtworkInventory: Sendable, Codable, Hashable {
    public let complete: Bool
    public let candidates: [LaunchArtworkCandidate]
    public var containerGeneration: String
    public var refreshNeeded: Bool

    public init(
        complete: Bool,
        candidates: [LaunchArtworkCandidate],
        containerGeneration: String = "",
        refreshNeeded: Bool = false
    ) {
        self.complete = complete
        self.candidates = candidates
        self.containerGeneration = containerGeneration
        self.refreshNeeded = refreshNeeded
    }
}

public struct LaunchArtworkAvailability: Sendable, Hashable {
    public let available: Bool
    public var retryable: Bool
    public var missing: Bool

    public init(available: Bool, retryable: Bool = false, missing: Bool = false) {
        self.available = available
        self.retryable = retryable
        self.missing = missing
    }
}

public enum LaunchArtworkCatalogEvent: Sendable, Equatable {
    case snapshot([LaunchArtworkApp])
    case upsert(LaunchArtworkApp)
    case remove(String)
}
