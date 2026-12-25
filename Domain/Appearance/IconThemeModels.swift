// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public struct IconThemeItem: Sendable, Hashable {
    public let bundleID: String
    public let title: String
    public let iconPNG: Data

    public init(bundleID: String, title: String, iconPNG: Data) {
        self.bundleID = bundleID
        self.title = title
        self.iconPNG = iconPNG
    }
}

public struct ThemedIconRecord: Identifiable, Codable, Sendable, Hashable {
    public let id: UUID
    public let bundleID: String
    public let webclipID: String
    public let title: String
    public let hideOriginal: Bool
    public let createdAt: Date
    public var replacedLayouts: [String]?

    public init(
        id: UUID = UUID(),
        bundleID: String,
        webclipID: String,
        title: String,
        hideOriginal: Bool,
        createdAt: Date = Date(),
        replacedLayouts: [String]? = nil
    ) {
        self.id = id
        self.bundleID = bundleID
        self.webclipID = webclipID
        self.title = title
        self.hideOriginal = hideOriginal
        self.createdAt = createdAt
        self.replacedLayouts = replacedLayouts
    }
}

public struct IconThemeApplyReceipt: Sendable, Hashable {
    public let record: ThemedIconRecord
    public let transactionID: UUID
    public let backupVersionID: UUID
    public let committedVersionID: UUID
    public let verifiedIconSHA256: String
    public let verifiedIconStateSHA256: String

    public init(
        record: ThemedIconRecord,
        transactionID: UUID,
        backupVersionID: UUID,
        committedVersionID: UUID,
        verifiedIconSHA256: String,
        verifiedIconStateSHA256: String
    ) {
        self.record = record
        self.transactionID = transactionID
        self.backupVersionID = backupVersionID
        self.committedVersionID = committedVersionID
        self.verifiedIconSHA256 = verifiedIconSHA256
        self.verifiedIconStateSHA256 = verifiedIconStateSHA256
    }
}

public struct IconThemeBatchReceipt: Sendable, Equatable {
    public let applied: [IconThemeApplyReceipt]
    public let failedItem: IconThemeItem?
    public let failureMessage: String?

    public var succeededAll: Bool {
        failedItem == nil
    }

    public init(
        applied: [IconThemeApplyReceipt],
        failedItem: IconThemeItem? = nil,
        failureMessage: String? = nil
    ) {
        self.applied = applied
        self.failedItem = failedItem
        self.failureMessage = failureMessage
    }
}

public enum IconThemeRestoreMode: String, Sendable, Hashable {
    /// Restores the initial IconState.plist / DesiredIconState.plist backup and removes all managed WebClips.
    case originalLayout
    /// Removes managed WebClips and restores only displaced slots in place, preserving later user layout edits.
    case removeClipsPreservingCurrentLayout
}

public protocol IconThemeEngineProtocol: Sendable {
    func scanHomeScreenApps() async throws -> [HomeScreenApp]
    func loadRecords() async throws -> [ThemedIconRecord]
    func hasOriginalLayoutBackup() async -> Bool
    func apply(
        bundleID: String,
        title: String,
        iconPNG: Data,
        hideOriginal: Bool
    ) async throws -> IconThemeApplyReceipt
    func applyBatch(
        _ items: [IconThemeItem],
        hideOriginal: Bool
    ) async throws -> IconThemeBatchReceipt
    func restore(_ record: ThemedIconRecord) async throws
    func restoreAll(mode: IconThemeRestoreMode) async throws
}
