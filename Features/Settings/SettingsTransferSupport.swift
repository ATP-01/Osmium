import Foundation
import UniformTypeIdentifiers

// MARK: - Read-only document access

public enum SettingsTransferDocumentError: Error, Sendable, Equatable, LocalizedError {
    case readFailed(fileName: String, reason: String)
    case writeFailed(fileName: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .readFailed(let fileName, let reason):
            return String(
                format: NSLocalizedString("error.transfer_read_failed", comment: ""),
                fileName,
                reason
            )
        case .writeFailed(let fileName, let reason):
            return String(
                format: NSLocalizedString("error.transfer_write_failed", comment: ""),
                fileName,
                reason
            )
        }
    }
}

/// Reads a user-selected document without touching any Osmium storage.
public enum SettingsDocumentReader {
    /// Reads at most `byteLimit + 1` bytes so oversize payloads still reach the engine's own limit check.
    public static func readData(from url: URL, byteLimit: Int) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return try handle.read(upToCount: byteLimit + 1) ?? Data()
        } catch {
            throw SettingsTransferDocumentError.readFailed(
                fileName: url.lastPathComponent,
                reason: error.localizedDescription
            )
        }
    }
}

// MARK: - Export staging

/// Stages export bytes in the temporary directory for sharing and verifies the reread digest.
public enum SettingsExportFileWriter {
    public static func exportDirectory() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumExports", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        } catch {
            throw SettingsTransferDocumentError.writeFailed(
                fileName: base.lastPathComponent,
                reason: error.localizedDescription
            )
        }
        return base
    }

    public static func write(_ data: Data, fileName: String, expectedSHA256: String) throws -> URL {
        let url = try exportDirectory().appendingPathComponent(fileName, isDirectory: false)
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw SettingsTransferDocumentError.writeFailed(
                fileName: fileName,
                reason: error.localizedDescription
            )
        }

        let reread: Data
        do {
            reread = try Data(contentsOf: url, options: .uncached)
        } catch {
            throw SettingsTransferDocumentError.readFailed(
                fileName: fileName,
                reason: error.localizedDescription
            )
        }
        guard ConfigBundleCodec.sha256Hex(reread) == expectedSHA256 else {
            throw SettingsTransferVerificationError.exportDigestMismatch(fileName: fileName)
        }
        return url
    }
}

// MARK: - Reread verification failures

/// Raised when a mutation returned a receipt but the independent reread disagreed with it.
public enum SettingsTransferVerificationError: Error, Sendable, Equatable, LocalizedError {
    case themeDigestMismatch(identifier: String)
    case activeThemeMismatch(expected: String, actual: String)
    case importedThemeStillPresent(identifier: String)
    case previousInstallationUnavailable
    case configStoreDigestMismatch(expected: String, actual: String)
    case migrationNotRecorded(String)
    case nothingToResume
    case exportDigestMismatch(fileName: String)
    case preferencesMismatch

    public var errorDescription: String? {
        switch self {
        case .themeDigestMismatch(let identifier):
            return String(
                format: NSLocalizedString("error.theme_digest_mismatch", comment: ""),
                identifier
            )
        case .activeThemeMismatch(let expected, let actual):
            return String(
                format: NSLocalizedString("error.active_theme_mismatch", comment: ""),
                expected,
                actual
            )
        case .importedThemeStillPresent(let identifier):
            return String(
                format: NSLocalizedString("error.imported_theme_still_present", comment: ""),
                identifier
            )
        case .previousInstallationUnavailable:
            return NSLocalizedString("error.previous_installation_unavailable", comment: "")
        case .configStoreDigestMismatch(let expected, let actual):
            return String(
                format: NSLocalizedString("error.config_store_digest_mismatch", comment: ""),
                expected,
                actual
            )
        case .migrationNotRecorded(let identifier):
            return String(
                format: NSLocalizedString("error.migration_not_recorded", comment: ""),
                identifier
            )
        case .nothingToResume:
            return NSLocalizedString("error.nothing_to_resume", comment: "")
        case .exportDigestMismatch(let fileName):
            return String(
                format: NSLocalizedString("error.export_digest_mismatch", comment: ""),
                fileName
            )
        case .preferencesMismatch:
            return NSLocalizedString("error.preferences_mismatch", comment: "")
        }
    }
}

// MARK: - Error text

public enum SettingsTransferErrorText {
    /// Surfaces the engine's own localized reason instead of a generic failure string.
    public static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}

// MARK: - Optional journal inspection

/// `ConfigMigrationProtocol` deliberately exposes no journal reader, so pages that can show the
/// real interrupted-migration record opt in through this additive protocol.
public protocol ConfigMigrationJournalReading: Sendable {
    func currentJournal() async throws -> ConfigMigrationJournalEntry?
}

extension ConfigMigrationEngine: ConfigMigrationJournalReading {}

// MARK: - Transfer documents

public extension UTType {
    /// `.wqtheme` packages and portable configuration bundles are JSON payloads; the picker accepts
    /// data files and the engine performs the real validation.
    static let osmiumTransferDocument: UTType = .data
}
