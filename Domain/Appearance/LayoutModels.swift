// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public struct HomeScreenApp: Identifiable, Codable, Sendable, Hashable {
    public let bundleID: String
    public let displayName: String

    public var id: String { bundleID }

    public init(bundleID: String, displayName: String) {
        self.bundleID = bundleID
        self.displayName = displayName
    }
}

public enum HomePageSlot: Sendable, Hashable {
    case app
    case folder(Int)
    case widget(Int)
}

public struct HomePageSummary: Identifiable, Sendable, Hashable {
    public let index: Int
    public let looseApps: [HomeScreenApp]
    public let folderCount: Int
    public let folderAppCount: Int
    public let widgetCount: Int
    public let slots: [HomePageSlot]

    public var id: Int { index }
    public var totalApps: Int { looseApps.count + folderAppCount }
    public var iconCount: Int { looseApps.count + folderCount + widgetCount }

    public init(
        index: Int,
        looseApps: [HomeScreenApp],
        folderCount: Int,
        folderAppCount: Int,
        widgetCount: Int,
        slots: [HomePageSlot]
    ) {
        self.index = index
        self.looseApps = looseApps
        self.folderCount = folderCount
        self.folderAppCount = folderAppCount
        self.widgetCount = widgetCount
        self.slots = slots
    }
}

public struct LayoutFolderPlan: Identifiable, Codable, Sendable, Hashable {
    public let id: UUID
    public var name: String
    public var apps: [HomeScreenApp]

    public init(id: UUID = UUID(), name: String, apps: [HomeScreenApp]) {
        self.id = id
        self.name = name
        self.apps = apps
    }
}

public enum LayoutActionKind: String, Codable, Sendable, Hashable {
    case group
    case sort
    case dissolve
    case none
}

public struct LayoutPlan: Identifiable, Sendable, Hashable {
    public let id: UUID
    public let action: LayoutActionKind
    public let descending: Bool
    public var dissolveFolders: Bool
    public let selectedPages: [Int]
    public let folders: [LayoutFolderPlan]
    public let remainingLoose: [HomeScreenApp]
    public let summaryText: String

    public init(
        id: UUID = UUID(),
        action: LayoutActionKind,
        descending: Bool = false,
        dissolveFolders: Bool = false,
        selectedPages: [Int],
        folders: [LayoutFolderPlan] = [],
        remainingLoose: [HomeScreenApp] = [],
        summaryText: String = ""
    ) {
        self.id = id
        self.action = action
        self.descending = descending
        self.dissolveFolders = dissolveFolders
        self.selectedPages = selectedPages
        self.folders = folders
        self.remainingLoose = remainingLoose
        self.summaryText = summaryText
    }
}

public struct LayoutSnapshot: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let name: String
    public let createdAt: Date
    public let pageCount: Int
    public let appCount: Int
    public var isAuto: Bool
    public let iconStateBlobDigest: String
    public let desiredIconStateBlobDigest: String?
    public let versionID: UUID?

    public init(
        id: UUID = UUID(),
        name: String,
        createdAt: Date = Date(),
        pageCount: Int,
        appCount: Int,
        isAuto: Bool = false,
        iconStateBlobDigest: String,
        desiredIconStateBlobDigest: String? = nil,
        versionID: UUID? = nil
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.pageCount = pageCount
        self.appCount = appCount
        self.isAuto = isAuto
        self.iconStateBlobDigest = iconStateBlobDigest
        self.desiredIconStateBlobDigest = desiredIconStateBlobDigest
        self.versionID = versionID
    }
}

public struct LayoutApplyReceipt: Sendable, Hashable {
    public let snapshotID: UUID?
    public let backupVersionID: UUID
    public let committedVersionID: UUID
    public let transactionID: UUID
    public let verifiedIconStateSHA256: String
    public let syncedDesiredIconState: Bool
    public let pageCount: Int
    public let appCount: Int
    public let widgetCount: Int

    public init(
        snapshotID: UUID?,
        backupVersionID: UUID,
        committedVersionID: UUID,
        transactionID: UUID,
        verifiedIconStateSHA256: String,
        syncedDesiredIconState: Bool,
        pageCount: Int,
        appCount: Int,
        widgetCount: Int
    ) {
        self.snapshotID = snapshotID
        self.backupVersionID = backupVersionID
        self.committedVersionID = committedVersionID
        self.transactionID = transactionID
        self.verifiedIconStateSHA256 = verifiedIconStateSHA256
        self.syncedDesiredIconState = syncedDesiredIconState
        self.pageCount = pageCount
        self.appCount = appCount
        self.widgetCount = widgetCount
    }
}

public protocol LayoutRepositoryProtocol: Sendable {
    func scanPages() async throws -> [HomePageSummary]
    func collectApps(on pages: [Int], includeFolders: Bool) async throws -> [HomeScreenApp]
    func buildQuickPlan(
        _ action: LayoutActionKind,
        descending: Bool,
        selectedPages: [Int]
    ) async throws -> LayoutPlan
    /// Non-mutating simulation of how selected pages will be packed. Does not write to disk.
    func previewPlan(_ plan: LayoutPlan) async throws -> [HomePageSummary]
    /// Applies a layout plan with strict icon multiset & widget conservation, backup, journal, and reread verification.
    func applyPlan(_ plan: LayoutPlan) async throws -> LayoutApplyReceipt
    func saveSnapshot(name: String) async throws -> LayoutSnapshot
    func listSnapshots() async throws -> [LayoutSnapshot]
    func deleteSnapshot(_ snapshotID: UUID) async throws
    func restoreSnapshot(_ snapshotID: UUID) async throws -> LayoutApplyReceipt
    /// Whether a pinned original-layout baseline exists for `restoreOriginal()`.
    /// UI must not offer restore-original without one.
    func hasOriginalBaseline() async -> Bool
    func restoreOriginal() async throws -> LayoutApplyReceipt
}
