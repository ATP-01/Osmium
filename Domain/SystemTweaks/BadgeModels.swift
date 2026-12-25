// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (BadgeStore.swift).
import Foundation

public struct AppBadgeItem: Identifiable, Hashable, Codable, Sendable {
    public let bundleID: String
    public let displayName: String
    public var badge: String

    public var id: String { bundleID }

    public init(bundleID: String, displayName: String, badge: String) {
        self.bundleID = bundleID
        self.displayName = displayName
        self.badge = badge
    }
}

public struct BadgeBackupSnapshot: Codable, Sendable, Equatable, Hashable {
    public let createdAt: Date
    public let badges: [String: String]

    public init(createdAt: Date = Date(), badges: [String: String]) {
        self.createdAt = createdAt
        self.badges = badges
    }
}

public struct BadgeWriteResult: Sendable, Equatable {
    public let receipt: WriteReceipt?
    public let activation: ActivationRequirement

    public init(receipt: WriteReceipt?, activation: ActivationRequirement = .respring) {
        self.receipt = receipt
        self.activation = activation
    }
}

public protocol BadgeRepositoryProtocol: Sendable {
    func loadBadges(displayNameMap: [String: String]) async throws -> [AppBadgeItem]
    func setBadge(_ value: String, for bundleID: String) async throws -> BadgeWriteResult
    func clearAllBadges() async throws -> BadgeWriteResult
    func loadBackupSnapshot() async throws -> BadgeBackupSnapshot?
    func restoreBackup() async throws -> BadgeWriteResult
}
