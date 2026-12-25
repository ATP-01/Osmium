// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public enum ThemePackageError: Error, Sendable, Equatable, LocalizedError {
    case payloadTooLarge(bytes: Int, limit: Int)
    case invalidJSON(String)
    case rootNotObject
    case invalidName(String)
    case missingAppearance
    case invalidAppearance(which: String, reason: String)
    case invalidColor(context: String, rawValue: String)
    case invalidTiles(String)
    case invalidResourceDigest(expected: String, actual: String)
    case themeNotFound(String)
    case builtInThemeProtected(String)
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .payloadTooLarge(let bytes, let limit):
            return "Theme payload is too large (\(bytes) bytes; maximum is \(limit) bytes)."
        case .invalidJSON(let detail):
            return "Theme payload is not valid JSON: \(detail)"
        case .rootNotObject:
            return "Theme file must contain a top-level JSON object."
        case .invalidName(let detail):
            return "Invalid theme name: \(detail)"
        case .missingAppearance:
            return "Theme must define at least one of \"dark\" or \"light\" appearances."
        case .invalidAppearance(let which, let reason):
            return "Invalid \"\(which)\" appearance: \(reason)"
        case .invalidColor(let context, let rawValue):
            return "Invalid color in \(context): \(rawValue)"
        case .invalidTiles(let reason):
            return "Invalid \"tiles\" section: \(reason)"
        case .invalidResourceDigest(let expected, let actual):
            return "Theme resource digest mismatch (expected \(expected.prefix(12)), got \(actual.prefix(12)))."
        case .themeNotFound(let identifier):
            return "Theme not found: \(identifier)"
        case .builtInThemeProtected(let identifier):
            return "Built-in theme \"\(identifier)\" cannot be deleted."
        case .ioFailed(let detail):
            return "Theme storage I/O failed: \(detail)"
        }
    }
}

public enum ConfigMigrationError: Error, Sendable, Equatable, LocalizedError {
    case payloadTooLarge(bytes: Int, limit: Int)
    case invalidJSON(String)
    case rootNotObject
    case unsupportedVersion(Int)
    case futureSchemaReadOnly(foundVersion: Int, maxSupportedVersion: Int)
    case invalidField(path: String, reason: String)
    case corruptedStore(String)
    case migrationFailed(migrationID: String, reason: String)
    case verificationFailed(expectedDigest: String, actualDigest: String)
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .payloadTooLarge(let bytes, let limit):
            return "Configuration payload is too large (\(bytes) bytes; maximum is \(limit) bytes)."
        case .invalidJSON(let detail):
            return "Configuration payload is not valid JSON: \(detail)"
        case .rootNotObject:
            return "Configuration payload must be a top-level JSON object."
        case .unsupportedVersion(let version):
            return "Unsupported configuration schema version: \(version)."
        case .futureSchemaReadOnly(let foundVersion, let maxSupportedVersion):
            return "Configuration schema version \(foundVersion) exceeds supported version \(maxSupportedVersion) and is open read-only."
        case .invalidField(let path, let reason):
            return "Invalid configuration field \"\(path)\": \(reason)"
        case .corruptedStore(let detail):
            return "Configuration store is corrupted: \(detail)"
        case .migrationFailed(let migrationID, let reason):
            return "Migration \(migrationID) failed: \(reason)"
        case .verificationFailed(let expectedDigest, let actualDigest):
            return "Configuration verification failed (expected \(expectedDigest.prefix(12)), got \(actualDigest.prefix(12)))."
        case .ioFailed(let detail):
            return "Configuration storage I/O failed: \(detail)"
        }
    }
}
