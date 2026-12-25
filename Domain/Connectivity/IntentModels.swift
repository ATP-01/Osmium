// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from WQ Files (WQShortcuts.h/.m/.swift) and Facet (BadgeIntents.swift / FacetWidgets.swift).

import Foundation

public enum IntentGate: String, Codable, Sendable, Equatable {
    case read
    case change
    case readAndChange
    case delete
    case badge
    case springBoardRefresh
}

/// Authorization policy evaluated before and after queue wait.
/// Read, change, and delete permissions are OFF by default.
public struct IntentAuthorizationPolicy: Codable, Sendable, Equatable {
    public var allowReadFiles: Bool
    public var allowChangeFiles: Bool
    public var allowDeleting: Bool
    public var allowBadgeControl: Bool
    public var allowSpringBoardRefresh: Bool
    /// Maximum time a queued intent may wait before being rejected as expired (default 20s).
    public var maxWaitInterval: TimeInterval

    public init(
        allowReadFiles: Bool = false,
        allowChangeFiles: Bool = false,
        allowDeleting: Bool = false,
        allowBadgeControl: Bool = false,
        allowSpringBoardRefresh: Bool = false,
        maxWaitInterval: TimeInterval = 20.0
    ) {
        self.allowReadFiles = allowReadFiles
        self.allowChangeFiles = allowChangeFiles
        self.allowDeleting = allowDeleting
        self.allowBadgeControl = allowBadgeControl
        self.allowSpringBoardRefresh = allowSpringBoardRefresh
        self.maxWaitInterval = maxWaitInterval
    }

    public static let defaultRestricted = IntentAuthorizationPolicy()
}

public enum IntentAction: Sendable, Equatable {
    // File actions (WQShortcuts)
    case listFolder(path: String)
    case getFile(path: String)
    case saveFile(localFilePath: String, folderPath: String, name: String, replace: Bool)
    case copy(sourcePath: String, destinationFolder: String)
    case move(sourcePath: String, destinationFolder: String)
    case rename(path: String, newName: String)
    case newFolder(folderPath: String, name: String)
    case delete(path: String)

    // App maintenance actions (WQShortcuts)
    case cleanAppCaches(bundleID: String)
    case cleanAllAppCaches
    case backupApp(bundleID: String)
    case backupAppGroup(groupID: String)
    case listBackups(identifier: String)
    case restoreBackup(backupPath: String)

    // Badge & SpringBoard actions (Facet BadgeIntents / Control Widgets)
    case clearAppBadge(bundleID: String)
    case clearAllBadges
    case clearBadgesAndRespring(bundleID: String?)
    case refreshSpringBoard

    public var requiredGate: IntentGate {
        switch self {
        case .listFolder, .getFile, .listBackups:
            return .read
        case .saveFile, .rename, .newFolder, .restoreBackup:
            return .change
        case .copy, .move, .backupApp, .backupAppGroup:
            return .readAndChange
        case .delete, .cleanAppCaches, .cleanAllAppCaches:
            return .delete
        case .clearAppBadge, .clearAllBadges:
            return .badge
        case .clearBadgesAndRespring:
            return .springBoardRefresh
        case .refreshSpringBoard:
            return .springBoardRefresh
        }
    }

    public var requiresBadgeAuthorization: Bool {
        switch self {
        case .clearAppBadge, .clearAllBadges, .clearBadgesAndRespring:
            return true
        default:
            return false
        }
    }

    public var requiresSpringBoardAuthorization: Bool {
        switch self {
        case .clearBadgesAndRespring, .refreshSpringBoard:
            return true
        default:
            return false
        }
    }

    public var isMutating: Bool {
        switch self {
        case .listFolder, .getFile, .listBackups:
            return false
        default:
            return true
        }
    }

    public var auditName: String {
        switch self {
        case .listFolder: return "listFolder"
        case .getFile: return "getFile"
        case .saveFile: return "saveFile"
        case .copy: return "copy"
        case .move: return "move"
        case .rename: return "rename"
        case .newFolder: return "newFolder"
        case .delete: return "delete"
        case .cleanAppCaches: return "cleanAppCaches"
        case .cleanAllAppCaches: return "cleanAllAppCaches"
        case .backupApp: return "backupApp"
        case .backupAppGroup: return "backupAppGroup"
        case .listBackups: return "listBackups"
        case .restoreBackup: return "restoreBackup"
        case .clearAppBadge: return "clearAppBadge"
        case .clearAllBadges: return "clearAllBadges"
        case .clearBadgesAndRespring: return "clearBadgesAndRespring"
        case .refreshSpringBoard: return "refreshSpringBoard"
        }
    }
}

public struct IntentRequest: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let action: IntentAction
    public let enqueuedAt: Date
    public let maxWaitIntervalOverride: TimeInterval?

    public init(
        id: UUID = UUID(),
        action: IntentAction,
        enqueuedAt: Date = Date(),
        maxWaitIntervalOverride: TimeInterval? = nil
    ) {
        self.id = id
        self.action = action
        self.enqueuedAt = enqueuedAt
        self.maxWaitIntervalOverride = maxWaitIntervalOverride
    }
}

public struct IntentDispatchResult: Sendable, Equatable {
    public let path: String?
    public let paths: [String]
    public let bytesFreed: UInt64
    public let message: String?
    public let respringRequested: Bool

    public init(
        path: String? = nil,
        paths: [String] = [],
        bytesFreed: UInt64 = 0,
        message: String? = nil,
        respringRequested: Bool = false
    ) {
        self.path = path
        self.paths = paths
        self.bytesFreed = bytesFreed
        self.message = message
        self.respringRequested = respringRequested
    }
}

public enum IntentDispatchError: Error, Sendable, Equatable, LocalizedError {
    case readNotAllowed
    case changeNotAllowed
    case deleteNotAllowed
    case badgeNotAllowed
    case springBoardRefreshNotAllowed
    case expired(waitedSeconds: TimeInterval, limitSeconds: TimeInterval)
    case invalidPath(String)
    case privateContainerForbidden(String)
    case invalidName(String)
    case itemAlreadyExists(String)
    case notFound(String)
    case backendUnavailable(String)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .readNotAllowed:
            return "Shortcuts may not read files. Enable Allow Shortcuts to Read Files in Settings."
        case .changeNotAllowed:
            return "Shortcuts may not change files. Enable Allow Shortcuts to Change Files in Settings."
        case .deleteNotAllowed:
            return "Global Allow Deleting must be enabled to delete, clear, or clean via Shortcuts."
        case .badgeNotAllowed:
            return "Badge control via Shortcuts/Control Center is disabled in Settings."
        case .springBoardRefreshNotAllowed:
            return "SpringBoard refresh via Shortcuts/Control Center is disabled in Settings."
        case .expired(let waited, let limit):
            return String(format: "Intent request expired after waiting %.2fs (limit %.2fs) and was not executed.", waited, limit)
        case .invalidPath(let path):
            return "Invalid file path: \(path)"
        case .privateContainerForbidden(let path):
            return "Access to Osmium's private container outside Documents is forbidden: \(path)"
        case .invalidName(let name):
            return "Invalid file or folder name: \(name)"
        case .itemAlreadyExists(let path):
            return "An item already exists at \(path)"
        case .notFound(let path):
            return "Item not found: \(path)"
        case .backendUnavailable(let detail):
            return "Backend unavailable: \(detail)"
        case .executionFailed(let detail):
            return detail
        }
    }
}

public struct BadgeAppDescriptor: Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public let displayName: String

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

public protocol IntentPolicyStore: Sendable {
    func currentPolicy() async -> IntentAuthorizationPolicy
    func updatePolicy(_ policy: IntentAuthorizationPolicy) async
}

public protocol IntentFileBackend: Sendable {
    func listFolder(at path: String) async throws -> [String]
    func exportFile(at path: String) async throws -> String
    func saveFile(localFilePath: String, into folderPath: String, name: String, replace: Bool) async throws -> String
    func copyItem(from sourcePath: String, into destinationFolder: String) async throws -> String
    func moveItem(from sourcePath: String, into destinationFolder: String) async throws -> String
    func renameItem(at path: String, to newName: String) async throws -> String
    func createFolder(named name: String, in folderPath: String) async throws -> String
    func deleteItem(at path: String) async throws
}

public protocol IntentAppMaintenanceBackend: Sendable {
    func cleanAppCaches(bundleID: String) async throws -> UInt64
    func cleanAllAppCaches() async throws -> UInt64
    func backupApp(bundleID: String) async throws -> String
    func backupAppGroup(groupID: String) async throws -> String
    func listBackups(identifier: String) async throws -> [String]
    func restoreBackup(backupPath: String) async throws -> String
}

public protocol IntentBadgeBackend: Sendable {
    func listBadgeApps() async throws -> [BadgeAppDescriptor]
    func clearBadge(for bundleID: String) async throws
    func clearAllBadges() async throws
}

public protocol IntentSpringBoardBackend: Sendable {
    func requestSpringBoardRefresh() async throws
}

/// Path and name validation rules ported from `WQShortcuts.m`.
public enum IntentPathValidator {
    public static func normalizedAbsolutePath(_ raw: String) -> String? {
        var path = raw.trimmingCharacters(in: .newlines)
        while path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        guard path.hasPrefix("/"), path.count >= 2, !path.contains("\0") else {
            return nil
        }
        let body = path.dropFirst()
        for part in body.split(separator: "/", omittingEmptySubsequences: false) {
            if part.isEmpty || part == "." || part == ".." {
                return nil
            }
        }
        return path
    }

    public static func isValidName(_ name: String) -> Bool {
        !name.isEmpty
            && !name.contains("/")
            && !name.contains("\\")
            && name != "."
            && name != ".."
            && !name.contains("\0")
    }

    /// Resolves symlinks in the longest existing prefix of `path` and
    /// re-appends the non-existent remainder, so a destination that does
    /// not exist yet is still checked through its parent symlink chain.
    public static func resolvedPath(_ path: String) -> String {
        var existing = URL(fileURLWithPath: path)
        var remainder: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path),
              existing.path != "/" {
            remainder.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }
        var resolved = existing.resolvingSymlinksInPath()
        for component in remainder {
            resolved = resolved.appendingPathComponent(component)
        }
        return canonicalVarPath(resolved.path)
    }

    /// Blocks access to the app's own home container outside its `Documents` folder.
    /// Symlinks are resolved first: a link outside the container that
    /// points into it is forbidden, and a destination under a symlinked
    /// parent is checked by where it would actually land.
    public static func isForbiddenPrivateContainerPath(_ path: String, appHomeDirectory: String) -> Bool {
        let canonicalHome = canonicalVarPath(URL(fileURLWithPath: appHomeDirectory).resolvingSymlinksInPath().path)
        let canonicalGiven = resolvedPath(path)
        guard !canonicalHome.isEmpty, !canonicalGiven.isEmpty else { return false }
        if canonicalGiven == canonicalHome { return true }
        let homePrefix = canonicalHome.hasSuffix("/") ? canonicalHome : canonicalHome + "/"
        guard canonicalGiven.hasPrefix(homePrefix) else { return false }
        let documents = (canonicalHome as NSString).appendingPathComponent("Documents")
        let docsPrefix = documents + "/"
        let insideDocuments = canonicalGiven == documents || canonicalGiven.hasPrefix(docsPrefix)
        return !insideDocuments
    }

    public static func canonicalVarPath(_ path: String) -> String {
        if path.hasPrefix("/var/") {
            return "/private" + path
        }
        return path
    }
}
