// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public enum AppearanceError: Error, Sendable, Equatable, LocalizedError {
    case authorizationFailed(String)
    case emptyPageSelection
    case iconMultisetMismatch(missing: [String: Int], extra: [String: Int])
    case widgetCountMismatch(expected: Int, actual: Int)
    case invalidLayoutStructure(String)
    case snapshotNotFound(UUID)
    case originalBackupMissing
    case invalidBundleID(String)
    case invalidIconTitle(String)
    case invalidIconImage
    case iconThemeRecordNotFound(UUID)
    case emptyBatch
    case unsafePath(String)
    case archiveInvalid(String)
    case sizeLimitExceeded(limit: Int, actual: Int)
    case externalModificationDetected(String)
    case deviceMismatch(expected: String, actual: String)
    case noCompatibleWallpaperDescriptors
    case posterBoardStoreNotFound
    case wallpaperPackNotFound(UUID)
    case nothingToRestore
    case videoUnreadable(String)
    case videoDurationOutOfBounds(duration: Double, limit: Double)
    case videoCountLimitExceeded(limit: Int, actual: Int)
    case videoFrameCountLimitExceeded(limit: Int, actual: Int)
    case videoTemplateMissing
    case carPlayCacheNotFound
    case unrecognizedCPBitmap(Int)
    case cpBitmapRenderFailed
    case cpBitmapVerificationFailed(String)
    case carPlayBackupMissing(String)
    case slotRollbackFailed(slot: String, originalError: String, rollbackError: String)
    case corruptFile(String)
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .authorizationFailed(let detail):
            return "System location authorization failed: \(detail)"
        case .emptyPageSelection:
            return "Select at least one Home Screen page."
        case .iconMultisetMismatch(let missing, let extra):
            return "Home Screen icon conservation failed (missing: \(missing.count), extra: \(extra.count)). Aborted without writing."
        case .widgetCountMismatch(let expected, let actual):
            return "Home Screen widget conservation failed (expected \(expected), actual \(actual)). Aborted without writing."
        case .invalidLayoutStructure(let reason):
            return "Invalid Home Screen layout structure: \(reason)"
        case .snapshotNotFound(let id):
            return "Layout snapshot \(id.uuidString) was not found."
        case .originalBackupMissing:
            return "No original layout backup is available to restore."
        case .invalidBundleID(let id):
            return "Invalid bundle identifier: \(id)"
        case .invalidIconTitle(let title):
            return "Invalid icon display title: \(title)"
        case .invalidIconImage:
            return "The supplied icon image data is empty or unreadable."
        case .iconThemeRecordNotFound(let id):
            return "Themed icon record \(id.uuidString) was not found."
        case .emptyBatch:
            return "No items were provided for this batch operation."
        case .unsafePath(let path):
            return "Unsafe path or symbolic link rejected: \(path)"
        case .archiveInvalid(let detail):
            return "Invalid wallpaper archive: \(detail)"
        case .sizeLimitExceeded(let limit, let actual):
            return "Size limit exceeded (\(actual) bytes > \(limit) bytes)."
        case .externalModificationDetected(let target):
            return "External modification detected at \(target); automatic overwrite or deletion aborted."
        case .deviceMismatch(let expected, let actual):
            return "Device identity mismatch (expected \(expected), actual \(actual))."
        case .noCompatibleWallpaperDescriptors:
            return "This package contains no compatible wallpaper descriptors."
        case .posterBoardStoreNotFound:
            return "PosterBoard descriptor store was not found in the authorized container."
        case .wallpaperPackNotFound(let id):
            return "Wallpaper pack \(id.uuidString) was not found."
        case .nothingToRestore:
            return "There are no applied wallpapers or defaults backups to restore."
        case .videoUnreadable(let detail):
            return "Video could not be read: \(detail)"
        case .videoDurationOutOfBounds(let duration, let limit):
            return String(format: "Video duration %.2fs exceeds allowed limit (0 < duration <= %.2fs).", duration, limit)
        case .videoCountLimitExceeded(let limit, let actual):
            return "Video count \(actual) exceeds allowed batch limit \(limit)."
        case .videoFrameCountLimitExceeded(let limit, let actual):
            return "Estimated video frame count \(actual) exceeds limit \(limit)."
        case .videoTemplateMissing:
            return "The VideoCAML descriptor template is unavailable."
        case .carPlayCacheNotFound:
            return "CarPlay wallpaper cache directory or slot file was not found."
        case .unrecognizedCPBitmap(let bytes):
            return "Unrecognized CPBitmap template (\(bytes) bytes)."
        case .cpBitmapRenderFailed:
            return "Failed to render image into target CPBitmap geometry."
        case .cpBitmapVerificationFailed(let fileName):
            return "Post-write verification failed for CarPlay slot \(fileName)."
        case .carPlayBackupMissing(let fileName):
            return "Original backup for CarPlay slot \(fileName) is missing or invalid."
        case .slotRollbackFailed(let slot, let originalError, let rollbackError):
            return "Rollback failed for CarPlay slot \(slot) after '\(originalError)': \(rollbackError)"
        case .corruptFile(let detail):
            return "Corrupt file: \(detail)"
        case .ioFailed(let detail):
            return "I/O failed: \(detail)"
        }
    }
}
