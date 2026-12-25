// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public struct MediaAuthorizedRoot: Sendable, Hashable, Codable {
    public let url: URL
    public let scopeIdentifier: String
    public let label: String?

    public init(url: URL, scopeIdentifier: String, label: String? = nil) {
        self.url = url.standardizedFileURL
        self.scopeIdentifier = scopeIdentifier
        self.label = label
    }
}

public struct MediaTargetApp: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    public var byteCount: Int64

    public init(id: String, name: String, byteCount: Int64 = 0) {
        self.id = id
        self.name = name
        self.byteCount = byteCount
    }
}

public struct MediaTransactionReceipt: Sendable, Hashable, Codable {
    public let taskID: UUID
    public let transactionIDs: [UUID]
    public let affectedPaths: [String]
    public let skippedPaths: [String]
    public let verified: Bool

    public init(
        taskID: UUID,
        transactionIDs: [UUID],
        affectedPaths: [String],
        skippedPaths: [String] = [],
        verified: Bool = true
    ) {
        self.taskID = taskID
        self.transactionIDs = transactionIDs
        self.affectedPaths = affectedPaths
        self.skippedPaths = skippedPaths
        self.verified = verified
    }
}

public enum MediaCustomizationError: Error, LocalizedError, Sendable, Equatable {
    case invalidIdentifier(String)
    case invalidPath(String)
    case invalidFileName(String)
    case fileChanged(String)
    case fileAlreadyExists(String)
    case fileNotFound(String)
    case audioLimitsExceeded(String)
    case unsupportedAudioFormat(String)
    case unsupportedAudioConversion(source: String, target: String)
    case audioDecodingFailed(String)
    case noOriginalBackup(String)
    case backupInvalid(String)
    case notAnAddedSound(String)
    case toneFilesLocked
    case noModifiableTones
    case invalidImage(String)
    case noLaunchArtworkFound
    case artworkLimitsExceeded(String)
    case keypadUnavailable(String)
    case keypadInvalidImages
    case keypadLimitsExceeded
    case keypadChanged(String)
    case keypadNoBackup
    case keypadBackupFailed(String)
    case keypadVerificationFailed(String)
    case keypadTransactionFailed(path: String, cause: String, rollbackFailures: [String])
    case dialerNoKeysSelected
    case captureStopped
    case captureImportInvalid(String)
    case assetBlockedForRecovery(assetID: String, transactionID: UUID)
    case verificationFailed(path: String, detail: String)
    case rollbackFailed(path: String, cause: String, rollbackError: String)
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidIdentifier(let id):
            return "Invalid bundle or scope identifier: \(id)"
        case .invalidPath(let path):
            return "Invalid or unsafe path: \(path)"
        case .invalidFileName(let name):
            return "Invalid file name: \(name)"
        case .fileChanged(let detail):
            return "The target file changed before applying: \(detail)"
        case .fileAlreadyExists(let path):
            return "A file already exists at \(path)."
        case .fileNotFound(let path):
            return "File not found: \(path)"
        case .audioLimitsExceeded(let detail):
            return "Audio exceeds size or duration limits: \(detail)"
        case .unsupportedAudioFormat(let format):
            return "Unsupported audio format: \(format)"
        case .unsupportedAudioConversion(let source, let target):
            return "Cannot convert audio from \(source) to \(target); matching format, sample rate, and channel count are required."
        case .audioDecodingFailed(let detail):
            return "Failed to decode audio: \(detail)"
        case .noOriginalBackup(let path):
            return "No verified original backup exists for \(path)."
        case .backupInvalid(let detail):
            return "Original backup is invalid or belongs to another file: \(detail)"
        case .notAnAddedSound(let path):
            return "Sound at \(path) was not added as a new override and cannot be deleted."
        case .toneFilesLocked:
            return "Call disclosure tone files are locked. Unlock them first."
        case .noModifiableTones:
            return "No modifiable call disclosure tone files were found."
        case .invalidImage(let detail):
            return "Invalid image data: \(detail)"
        case .noLaunchArtworkFound:
            return "No launch artwork snapshots were found."
        case .artworkLimitsExceeded(let detail):
            return "Launch artwork limits exceeded: \(detail)"
        case .keypadUnavailable(let detail):
            return "Keypad artwork is unavailable: \(detail)"
        case .keypadInvalidImages:
            return "A complete set of ten valid PNG key images is required."
        case .keypadLimitsExceeded:
            return "Keypad image or file-count limits were exceeded."
        case .keypadChanged(let path):
            return "The keypad files changed before applying: \(path)"
        case .keypadNoBackup:
            return "No saved keypad artwork backup is available."
        case .keypadBackupFailed(let detail):
            return "Could not save or validate the keypad artwork backup: \(detail)"
        case .keypadVerificationFailed(let path):
            return "Could not verify the written keypad artwork at \(path)."
        case .keypadTransactionFailed(let path, let cause, let failures):
            let recovery = failures.isEmpty
                ? "Previous bytes were verified for all attempted files."
                : "Rollback failed for: \(failures.joined(separator: ", "))"
            return "Keypad transaction failed at \(path): \(cause). \(recovery)"
        case .dialerNoKeysSelected:
            return "Select at least one dialer key image before applying."
        case .captureStopped:
            return "Capture session is stopped."
        case .captureImportInvalid(let detail):
            return "Invalid capture record import: \(detail)"
        case .assetBlockedForRecovery(let assetID, let txID):
            return "Asset \(assetID) is blocked by unresolved transaction \(txID.uuidString)."
        case .verificationFailed(let path, let detail):
            return "Post-write verification failed for \(path): \(detail)"
        case .rollbackFailed(let path, let cause, let rollbackError):
            return "Operation failed for \(path) (\(cause)) and rollback also failed: \(rollbackError)"
        case .ioFailed(let detail):
            return "I/O failed: \(detail)"
        }
    }
}
