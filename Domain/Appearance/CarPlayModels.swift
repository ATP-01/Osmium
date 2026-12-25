// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public enum CarPlayAppearance: String, Codable, Sendable, Hashable {
    case dark
    case light
    case unknown
}

public enum CarPlayChannelOrder: String, Codable, Sendable, Hashable, CaseIterable, Identifiable {
    case bgra
    case rgba

    public var id: String { rawValue }
    public var label: String { rawValue.uppercased() }
}

public struct CarPlaySlot: Identifiable, Codable, Sendable, Hashable {
    public let fileName: String
    public let appearance: CarPlayAppearance
    public let bytes: Int
    public let width: Int?
    public let height: Int?
    public let hasBackup: Bool

    public var id: String { fileName }

    public init(
        fileName: String,
        appearance: CarPlayAppearance,
        bytes: Int,
        width: Int? = nil,
        height: Int? = nil,
        hasBackup: Bool = false
    ) {
        self.fileName = fileName
        self.appearance = appearance
        self.bytes = bytes
        self.width = width
        self.height = height
        self.hasBackup = hasBackup
    }
}

public enum CarPlaySlotScope: Sendable, Hashable {
    case single(String)
    case darkOnly
    case lightOnly
    case all
    case selected([String])
}

public struct CarPlaySlotApplyOutcome: Sendable, Hashable {
    public let fileName: String
    public let verifiedSHA256: String
    public let bytes: Int
    public let width: Int
    public let height: Int
    public let transactionID: UUID
    public let backupVersionID: UUID
    public let committedVersionID: UUID

    public init(
        fileName: String,
        verifiedSHA256: String,
        bytes: Int,
        width: Int,
        height: Int,
        transactionID: UUID,
        backupVersionID: UUID,
        committedVersionID: UUID
    ) {
        self.fileName = fileName
        self.verifiedSHA256 = verifiedSHA256
        self.bytes = bytes
        self.width = width
        self.height = height
        self.transactionID = transactionID
        self.backupVersionID = backupVersionID
        self.committedVersionID = committedVersionID
    }
}

public struct CarPlayBatchApplyReceipt: Sendable, Hashable {
    public let appliedSlots: [CarPlaySlotApplyOutcome]

    public init(appliedSlots: [CarPlaySlotApplyOutcome]) {
        self.appliedSlots = appliedSlots
    }
}

public protocol CarPlaySlotEngineProtocol: Sendable {
    func listSlots() async throws -> [CarPlaySlot]
    /// Renders a PNG preview of `imageData` fitted into `slotFileName`'s exact geometry.
    /// Does not modify any file, backup, version, or journal on disk.
    func renderPreviewPNG(
        imageData: Data,
        for slotFileName: String,
        order: CarPlayChannelOrder
    ) async throws -> Data
    /// Applies `imageData` across all slots matched by `scope` with full pre-validation,
    /// per-slot reread verification, Osmium version/journal recording, and reverse rollback on mid-batch interruption.
    func apply(
        imageData: Data,
        to scope: CarPlaySlotScope,
        order: CarPlayChannelOrder
    ) async throws -> CarPlayBatchApplyReceipt
    func restore(slotFileName: String) async throws
    func restoreAll() async throws -> Int
}
