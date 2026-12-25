import Foundation

public enum OsmiumError: Error, Sendable, Equatable, LocalizedError {
    case invalidFileName(String)
    case pathOutsideWorkspace(String)
    case fileNotFound(String)
    case fileAlreadyExists(String)
    case cannotMoveIntoSelf(String)
    case notADirectory(String)
    case fileTooLargeForTextEditing(bytes: Int64, limit: Int64)
    case assetBlockedForRecovery(assetID: String, transactionID: UUID)
    case baselineConflict(expectedHash: String?, actualHash: String?)
    case verificationMismatch(expectedHash: String?, actualHash: String?)
    case verificationExistenceMismatch(expectedExisted: Bool, actualExisted: Bool)
    case stagingVerificationFailed
    case rollbackFailed(originalError: String, rollbackError: String)
    case versionNotFound(UUID)
    case blobMissing(String)
    case blobIntegrityFailed(expected: String, actual: String)
    case transactionNotFound(UUID)
    case transactionNotBlocked(UUID)
    case cancelled
    case encodingFailed
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidFileName(let name):
            return String(
                format: NSLocalizedString("error.invalid_file_name", comment: ""),
                name
            )
        case .pathOutsideWorkspace(let path):
            return String(
                format: NSLocalizedString("error.path_outside_workspace", comment: ""),
                path
            )
        case .fileNotFound(let path):
            return String(
                format: NSLocalizedString("error.file_not_found", comment: ""),
                path
            )
        case .fileAlreadyExists(let name):
            return String(
                format: NSLocalizedString("error.file_already_exists", comment: ""),
                name
            )
        case .cannotMoveIntoSelf(let path):
            return String(
                format: NSLocalizedString("error.cannot_move_into_self", comment: ""),
                path
            )
        case .notADirectory(let path):
            return String(
                format: NSLocalizedString("error.not_a_directory", comment: ""),
                path
            )
        case .fileTooLargeForTextEditing(let bytes, let limit):
            return String(
                format: NSLocalizedString("error.file_too_large_text", comment: ""),
                ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file),
                ByteCountFormatter.string(fromByteCount: limit, countStyle: .file)
            )
        case .assetBlockedForRecovery(let assetID, _):
            return String(
                format: NSLocalizedString("error.asset_blocked_recovery", comment: ""),
                assetID
            )
        case .baselineConflict(let expectedHash, let actualHash):
            return String(
                format: NSLocalizedString("error.baseline_conflict", comment: ""),
                Self.formatDigest(expectedHash),
                Self.formatDigest(actualHash)
            )
        case .verificationMismatch(let expectedHash, let actualHash):
            return String(
                format: NSLocalizedString("error.verification_mismatch", comment: ""),
                Self.formatDigest(expectedHash),
                Self.formatDigest(actualHash)
            )
        case .verificationExistenceMismatch(let expectedExisted, let actualExisted):
            return String(
                format: NSLocalizedString("error.verification_existence_mismatch", comment: ""),
                Self.formatExistence(expectedExisted),
                Self.formatExistence(actualExisted)
            )
        case .stagingVerificationFailed:
            return NSLocalizedString("error.staging_verification_failed", comment: "")
        case .rollbackFailed(let originalError, let rollbackError):
            return String(
                format: NSLocalizedString("error.rollback_failed", comment: ""),
                originalError,
                rollbackError
            )
        case .versionNotFound:
            return NSLocalizedString("error.version_not_found", comment: "")
        case .blobMissing:
            return NSLocalizedString("error.blob_missing", comment: "")
        case .blobIntegrityFailed(let expected, let actual):
            return String(
                format: NSLocalizedString("error.blob_integrity_failed", comment: ""),
                Self.formatDigest(expected),
                Self.formatDigest(actual)
            )
        case .transactionNotFound:
            return NSLocalizedString("error.transaction_not_found", comment: "")
        case .transactionNotBlocked:
            return NSLocalizedString("error.transaction_not_blocked", comment: "")
        case .cancelled:
            return NSLocalizedString("error.cancelled", comment: "")
        case .encodingFailed:
            return NSLocalizedString("error.encoding_failed", comment: "")
        case .ioFailed(let detail):
            return String(
                format: NSLocalizedString("error.io_failed", comment: ""),
                detail
            )
        }
    }

    private static func formatDigest(_ hash: String?) -> String {
        guard let hash, !hash.isEmpty else {
            return NSLocalizedString("common.absent", comment: "")
        }
        return String(hash.prefix(12))
    }

    private static func formatExistence(_ existed: Bool) -> String {
        NSLocalizedString(existed ? "common.present" : "common.absent", comment: "")
    }
}
