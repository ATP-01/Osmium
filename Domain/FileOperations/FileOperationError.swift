import Foundation

public enum FileOperationError: Error, Sendable, Equatable, Hashable, LocalizedError {
    case invalidPath(String)
    case pathTraversalDetected(String)
    case pathOutsideRoot(String)
    case itemNotFound(String)
    case alreadyExists(String)
    case typeMismatch(source: String, destination: String)
    case identityChanged(String)
    case protectedPath(String)
    case sqliteFamilyConflict(String)
    case permissionDenied(String)
    case unsupportedFileType(String)
    case xattrFailed(path: String, name: String, errno: Int32)
    case trashError(String)
    case archiveDamaged(String)
    case archiveUnsupported(String)
    case archiveLimitExceeded(String)
    case cancelled
    case rollbackFailed(original: String, rollback: String)
    case windowLimitReached(Int)
    case ioFailed(path: String?, errno: Int32, message: String)

    public var errorDescription: String? {
        switch self {
        case .invalidPath(let path):
            return "Invalid path: \(path)"
        case .pathTraversalDetected(let path):
            return "Unsafe path traversal rejected: \(path)"
        case .pathOutsideRoot(let path):
            return "Path escapes allowed root: \(path)"
        case .itemNotFound(let path):
            return "Item not found: \(path)"
        case .alreadyExists(let path):
            return "Item already exists: \(path)"
        case .typeMismatch(let source, let destination):
            return "Item type mismatch between \(source) and \(destination)"
        case .identityChanged(let path):
            return "Item changed or was replaced after selection: \(path)"
        case .protectedPath(let path):
            return "Protected path cannot be modified: \(path)"
        case .sqliteFamilyConflict(let detail):
            return "SQLite database family conflict: \(detail)"
        case .permissionDenied(let path):
            return "Permission denied: \(path)"
        case .unsupportedFileType(let path):
            return "Unsupported file type: \(path)"
        case .xattrFailed(let path, let name, let code):
            return "Extended attribute '\(name)' failed on \(path) (errno \(code))"
        case .trashError(let detail):
            return "Trash operation failed: \(detail)"
        case .archiveDamaged(let detail):
            return "Archive is damaged: \(detail)"
        case .archiveUnsupported(let detail):
            return "Unsupported archive feature: \(detail)"
        case .archiveLimitExceeded(let detail):
            return "Archive limit exceeded: \(detail)"
        case .cancelled:
            return "Operation was cancelled."
        case .rollbackFailed(let original, let rollback):
            return "Operation failed (\(original)) and rollback also failed (\(rollback))."
        case .windowLimitReached(let limit):
            return "Maximum window limit (\(limit)) reached."
        case .ioFailed(let path, let code, let message):
            if let path {
                return "I/O failed at \(path) (errno \(code)): \(message)"
            }
            return "I/O failed (errno \(code)): \(message)"
        }
    }
}
