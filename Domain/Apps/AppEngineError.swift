import Darwin
import Foundation

public enum AppEngineError: Error, Sendable, Equatable, LocalizedError {
    case invalidBundleID(String)
    case unsafeArchivePath(String)
    case unsupportedArchiveFormat(String)
    case encryptedArchiveNotSupported
    case archiveCorrupted(String)
    case archiveSizeLimitExceeded(limit: UInt64)
    case ambiguousImportRoot([String])
    case missingBackupParts(String)
    case backupManifestInvalid(String)
    case backupContentHashMismatch(part: String)
    case containerIdentityMismatch(String)
    case instanceIsolationViolation(expected: String, actual: String)
    case restoreJournalActive(String)
    case restoreJournalUnknownState
    case restoreTargetNotFound(String)
    case excludedTargetProtected(String)
    case protectedSystemPath(String)
    case invalidCustomCacheTarget(String)
    case targetChangedSinceScan(String)
    case sourceKeptChanging(String)
    case cancelled
    case ioFailed(String)
    case posixFailed(operation: String, code: Int32)

    /// Raw POSIX errno preserved by ``posixFailed``; `0` when the error did not originate from a POSIX call.
    public var posixErrno: Int32 {
        if case .posixFailed(_, let code) = self { return code }
        return 0
    }

    public var errorDescription: String? {
        switch self {
        case .invalidBundleID(let id):
            return "Invalid bundle or group identifier: \(id)"
        case .unsafeArchivePath(let path):
            return "Unsafe archive entry path rejected: \(path)"
        case .unsupportedArchiveFormat(let detail):
            return "Unsupported backup archive format: \(detail)"
        case .encryptedArchiveNotSupported:
            return "Encrypted archives are not supported."
        case .archiveCorrupted(let detail):
            return "Archive is corrupted: \(detail)"
        case .archiveSizeLimitExceeded(let limit):
            return "Archive exceeds maximum allowed extraction size (\(limit) bytes)."
        case .ambiguousImportRoot(let candidates):
            return "Backup contains multiple candidate app roots: \(candidates.joined(separator: ", "))"
        case .missingBackupParts(let detail):
            return "Backup is missing required data parts: \(detail)"
        case .backupManifestInvalid(let detail):
            return "Backup manifest is invalid: \(detail)"
        case .backupContentHashMismatch(let part):
            return "Backup content digest mismatch for part \(part)."
        case .containerIdentityMismatch(let detail):
            return "Target container identity check failed: \(detail)"
        case .instanceIsolationViolation(let expected, let actual):
            return "Instance isolation violation: expected \(expected), got \(actual)."
        case .restoreJournalActive(let detail):
            return "An interrupted restore journal is still active: \(detail)"
        case .restoreJournalUnknownState:
            return "The existing restore recovery journal has an unknown state."
        case .restoreTargetNotFound(let detail):
            return "Restore target not found: \(detail)"
        case .excludedTargetProtected(let detail):
            return "Target is excluded and protected from deletion: \(detail)"
        case .protectedSystemPath(let path):
            return "Path is protected and cannot be modified or deleted: \(path)"
        case .invalidCustomCacheTarget(let detail):
            return "Invalid custom cache target: \(detail)"
        case .targetChangedSinceScan(let detail):
            return "Target changed on disk since scan: \(detail)"
        case .sourceKeptChanging(let detail):
            return "Source files kept changing during backup: \(detail)"
        case .cancelled:
            return "The operation was cancelled."
        case .ioFailed(let detail):
            return "Filesystem I/O failed: \(detail)"
        case .posixFailed(let operation, let code):
            return "Filesystem I/O failed: \(operation) (\(code)): \(String(cString: strerror(code)))"
        }
    }
}
