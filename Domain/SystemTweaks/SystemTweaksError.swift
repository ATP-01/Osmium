// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public enum SystemTweaksError: Error, Sendable, Equatable, LocalizedError {
    case invalidPlist(String)
    case invalidValue(String)
    case accessDenied(String)
    case baselineChanged(String)
    case generationMismatch(
        expectedUUID: String?,
        actualUUID: String?,
        expectedVersion: String?,
        actualVersion: String?,
        expectedCacheDataBytes: Int?,
        actualCacheDataBytes: Int?
    )
    case deviceIdentityMismatch(String)
    case deviceIdentityMutationForbidden
    case cacheLayoutUnsupported(String)
    case unrelatedCacheBytesModified
    case missingOriginalBaseline(String)
    case regionConflict(salesRegionCode: String, standaloneRegionCode: String)
    case backupVerificationFailed(String)
    case writeVerificationFailed(String)
    case rollbackFailed(String)
    case validationFailed(String)
    case respringForbidden(String)
    case sqliteFailed(String)
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPlist(let message):
            return "Invalid property list: \(message)"
        case .invalidValue(let message):
            return "Invalid value: \(message)"
        case .accessDenied(let message):
            return "Access denied: \(message)"
        case .baselineChanged(let message):
            return "Baseline changed: \(message)"
        case .generationMismatch(let expectedUUID, let actualUUID, let expectedVersion, let actualVersion, let expectedBytes, let actualBytes):
            return "MobileGestalt cache generation mismatch (UUID \(expectedUUID ?? "nil") vs \(actualUUID ?? "nil"), version \(expectedVersion ?? "nil") vs \(actualVersion ?? "nil"), CacheData \(expectedBytes.map(String.init) ?? "nil")B vs \(actualBytes.map(String.init) ?? "nil")B)."
        case .deviceIdentityMismatch(let message):
            return "Device identity mismatch: \(message)"
        case .deviceIdentityMutationForbidden:
            return "Device identity fields cannot be modified in a live device MobileGestalt plist."
        case .cacheLayoutUnsupported(let message):
            return "Unsupported MobileGestalt cache layout: \(message)"
        case .unrelatedCacheBytesModified:
            return "MobileGestalt CacheData edit modified unrelated cache bytes."
        case .missingOriginalBaseline(let message):
            return "Original baseline unavailable: \(message)"
        case .regionConflict(let salesCode, let standaloneCode):
            return "Conflicting region selection: sales region code '\(salesCode)' differs from standalone region code '\(standaloneCode)'."
        case .backupVerificationFailed(let message):
            return "Backup verification failed: \(message)"
        case .writeVerificationFailed(let message):
            return "Write verification failed: \(message)"
        case .rollbackFailed(let message):
            return "Rollback failed: \(message)"
        case .validationFailed(let message):
            return "Validation failed: \(message)"
        case .respringForbidden(let message):
            return "SpringBoard refresh forbidden: \(message)"
        case .sqliteFailed(let message):
            return "SQLite error: \(message)"
        case .ioFailed(let message):
            return "I/O error: \(message)"
        }
    }
}
