// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX (SharedPlistInbox.swift / SharedImportQueue.swift) for Osmium.

import Foundation

public enum ImportAttachmentKind: String, Codable, Sendable, CaseIterable, Hashable {
    case mobileGestaltPlist
    case wallpaperArchive
    case inspectorArchive
    case theme
    case configMigration

    public var titleKey: String { "shortcuts.kind.\(rawValue)" }

    public var maxByteCount: Int {
        switch self {
        case .mobileGestaltPlist: return 16 * 1024 * 1024
        case .wallpaperArchive: return 256 * 1024 * 1024
        case .inspectorArchive: return 32 * 1024 * 1024
        case .theme: return 64 * 1024
        case .configMigration: return 2 * 1024 * 1024
        }
    }

    public var payloadFilename: String {
        switch self {
        case .mobileGestaltPlist: return "document.plist"
        case .wallpaperArchive, .inspectorArchive: return "document.archive"
        case .theme: return "document.wqtheme"
        case .configMigration: return "document.json"
        }
    }

    public var subdirectoryName: String? {
        switch self {
        case .mobileGestaltPlist: return nil
        case .wallpaperArchive: return "Wallpapers"
        case .inspectorArchive: return "InspectorArchives"
        case .theme: return "Themes"
        case .configMigration: return "ConfigMigrations"
        }
    }

    public var defaultDisplayName: String {
        switch self {
        case .mobileGestaltPlist: return "MobileGestalt.plist"
        case .wallpaperArchive: return "Wallpaper.tendies"
        case .inspectorArchive: return "Archive.zip"
        case .theme: return "Theme.wqtheme"
        case .configMigration: return "Migration.json"
        }
    }

    public static func inferKind(forFilename name: String) -> ImportAttachmentKind? {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "plist":
            return .mobileGestaltPlist
        case "tendies", "tendis":
            return .wallpaperArchive
        case "wqtheme":
            return .theme
        case "json":
            return .configMigration
        case "zip":
            return .inspectorArchive
        default:
            return nil
        }
    }

    public static func isWallpaperArchiveName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ext == "tendies" || ext == "tendis" || ext == "zip"
    }
}

public struct ImportInboxEntry: Codable, Identifiable, Sendable, Equatable, Hashable {
    public let id: UUID
    public let name: String
    public let kind: ImportAttachmentKind
    public let created: Date
    public let byteCount: Int
    public let sha256: String
    public let sealed: Bool

    public init(
        id: UUID,
        name: String,
        kind: ImportAttachmentKind,
        created: Date,
        byteCount: Int,
        sha256: String,
        sealed: Bool = true
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.created = created
        self.byteCount = byteCount
        self.sha256 = sha256
        self.sealed = sealed
    }
}

public enum ImportInboxError: Error, Sendable, Equatable, LocalizedError {
    case invalidNamespace(String)
    case invalidQueue
    case unsealedEntry(UUID)
    case integrityMismatch(expected: String, actual: String)
    case byteCountMismatch(expected: Int, actual: Int)
    case payloadTooLarge(limit: Int)
    case invalidMobileGestaltPlist
    case invalidArchive
    case invalidJSONPayload
    case specialFileRejected
    case noAccessibleContainer
    case ioFailed(code: Int, retryable: Bool)

    public var isRetryable: Bool {
        switch self {
        case .ioFailed(_, let retryable):
            return retryable
        default:
            return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidNamespace(let ns):
            return "Invalid share inbox namespace: \(ns)"
        case .invalidQueue:
            return "The shared attachment could not be read from the sealed inbox."
        case .unsealedEntry(let id):
            return "Entry \(id.uuidString) is not sealed and cannot be imported."
        case .integrityMismatch:
            return "The shared attachment failed SHA-256 verification."
        case .byteCountMismatch(let expected, let actual):
            return "Attachment size mismatch (expected \(expected), read \(actual))."
        case .payloadTooLarge(let limit):
            return "Attachment exceeds the maximum allowed size of \(limit) bytes."
        case .invalidMobileGestaltPlist:
            return "Choose a valid MobileGestalt plist containing a CacheExtra dictionary."
        case .invalidArchive:
            return "The shared archive is invalid or exceeds the size limit."
        case .invalidJSONPayload:
            return "The shared JSON/theme document is invalid."
        case .specialFileRejected:
            return "Non-regular files and symbolic links are rejected by the sealed inbox."
        case .noAccessibleContainer:
            return "No signed shared container is accessible for attachment delivery."
        case .ioFailed(let code, _):
            return "Inbox I/O error (POSIX \(code))."
        }
    }

    public static func canRetry(_ error: Error, depth: Int = 0) -> Bool {
        if error is CancellationError { return true }
        if let inboxError = error as? ImportInboxError { return inboxError.isRetryable }
        guard depth < 8 else { return false }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            let retryCodes: Set<Int> = [
                Int(EACCES), Int(EPERM), Int(EBUSY), Int(EAGAIN),
                Int(EINTR), Int(EMFILE), Int(ENFILE), Int(ETIMEDOUT)
            ]
            if retryCodes.contains(nsError.code) { return true }
        }
        if nsError.domain == NSCocoaErrorDomain {
            let retryCocoa: Set<Int> = [
                CocoaError.fileReadNoPermission.rawValue,
                CocoaError.fileLocking.rawValue,
                CocoaError.userCancelled.rawValue
            ]
            if retryCocoa.contains(nsError.code) { return true }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return canRetry(underlying, depth: depth + 1)
        }
        return false
    }
}

public enum ImportPreparation<Offer: Sendable>: Sendable {
    case ready(Offer)
    case rejected(String)
    case deferred(String?)
}

public enum ImportQueueSelection<Offer: Sendable>: Sendable {
    case ready(Offer)
    case deferred(String?)
    case empty(lastRejection: String?)

    public var blocksAutomaticRead: Bool {
        if case .empty = self { return false }
        return true
    }
}
