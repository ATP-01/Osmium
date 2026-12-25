// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Darwin
import Foundation

/// Caller-supplied authorizer mapping each `AppearanceSystemLocation` to an authorized directory URL.
/// On device this wraps a SystemAccess lease; in tests it maps to temporary directories.
public struct ClosureLocationAuthorizer: AppearanceLocationAuthorizer {
    private let resolver: @Sendable (AppearanceSystemLocation) async throws -> URL

    public init(resolver: @escaping @Sendable (AppearanceSystemLocation) async throws -> URL) {
        self.resolver = resolver
    }

    public init(locations: [AppearanceSystemLocation: URL]) {
        self.resolver = { location in
            guard let url = locations[location] else {
                throw AppearanceError.authorizationFailed("No authorized directory configured for \(location.identifier).")
            }
            return url
        }
    }

    public func withAuthorizedRoot<T: Sendable>(
        for location: AppearanceSystemLocation,
        operation: @Sendable (URL) async throws -> T
    ) async throws -> T {
        let root = try await resolver(location).standardizedFileURL
        let fm = FileManager()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            throw AppearanceError.authorizationFailed("Authorized root does not exist or is not a directory: \(location.identifier)")
        }
        let values = try root.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard values.isSymbolicLink != true else {
            throw AppearanceError.unsafePath(root.path)
        }
        return try await operation(root)
    }
}

enum AppearanceFileIO {
    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Reads file data if present; returns `nil` strictly when absent.
    /// Empty files return `Data()` (not `nil`), and unreadable files throw.
    static func readOptional(at url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url, options: .uncached)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return nil
        }
    }

    static func readPlistDictionary(_ data: Data, at url: URL) throws -> [String: Any] {
        let value: Any
        do {
            value = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw AppearanceError.corruptFile("\(url.lastPathComponent): \(error.localizedDescription)")
        }
        guard let dict = value as? [String: Any] else {
            throw AppearanceError.corruptFile("\(url.lastPathComponent) is not a property list dictionary.")
        }
        return dict
    }

    static func encodeBinaryPlist(_ dictionary: [String: Any]) throws -> Data {
        let data = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .binary, options: 0)
        guard data.starts(with: Data("bplist00".utf8)) else {
            throw AppearanceError.corruptFile("Encoded plist failed bplist00 signature validation.")
        }
        return data
    }

    /// Atomically stages, fsyncs, renames, and independently rereads + verifies SHA-256 on disk.
    static func writeAtomicVerified(_ data: Data, to destinationURL: URL) throws {
        let fm = FileManager()
        let parent = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        let expectedHash = sha256Hex(data)
        let tempURL = parent.appendingPathComponent(".osmium-tmp-\(UUID().uuidString)")
        do {
            try writeAndSyncNewFile(data, to: tempURL)
            try atomicRename(from: tempURL, to: destinationURL)
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }

        let reread = try Data(contentsOf: destinationURL, options: .uncached)
        let actualHash = sha256Hex(reread)
        guard reread.count == data.count, actualHash == expectedHash else {
            throw AppearanceError.ioFailed(
                "Post-write verification mismatch for \(destinationURL.lastPathComponent) (expected \(expectedHash.prefix(12)), actual \(actualHash.prefix(12)))."
            )
        }
    }

    /// Overwrites an existing file in place (`O_WRONLY | O_TRUNC` + full write loop + `fsync`)
    /// and independently rereads + verifies SHA-256 on disk.
    static func writeInPlaceVerified(_ data: Data, to targetURL: URL) throws {
        let expectedHash = sha256Hex(data)
        let fd = targetURL.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
            guard let pathPtr else { return -1 }
            return Darwin.open(pathPtr, O_WRONLY | O_TRUNC)
        }
        guard fd >= 0 else {
            let code = errno
            throw AppearanceError.ioFailed("open(\(targetURL.lastPathComponent)): \(String(cString: strerror(code)))")
        }

        var writeError: Error?
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    writeError = AppearanceError.ioFailed(
                        "write(\(targetURL.lastPathComponent)): \(String(cString: strerror(code)))"
                    )
                    break
                }
                if written == 0 {
                    writeError = AppearanceError.ioFailed("Short write (0 bytes) on \(targetURL.lastPathComponent).")
                    break
                }
                offset += written
            }
        }

        let syncResult = Darwin.fsync(fd)
        let closeResult = Darwin.close(fd)

        if let writeError {
            throw writeError
        }
        if syncResult != 0 {
            let code = errno
            throw AppearanceError.ioFailed("fsync(\(targetURL.lastPathComponent)): \(String(cString: strerror(code)))")
        }
        if closeResult != 0 {
            let code = errno
            throw AppearanceError.ioFailed("close(\(targetURL.lastPathComponent)): \(String(cString: strerror(code)))")
        }

        let reread = try Data(contentsOf: targetURL, options: .uncached)
        let actualHash = sha256Hex(reread)
        guard reread.count == data.count, actualHash == expectedHash else {
            throw AppearanceError.ioFailed(
                "In-place verification mismatch for \(targetURL.lastPathComponent) (expected \(expectedHash.prefix(12)), actual \(actualHash.prefix(12)))."
            )
        }
    }

    static func removeIfPresent(at url: URL) throws {
        let fm = FileManager()
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
    }

    static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func writeAndSyncNewFile(_ data: Data, to fileURL: URL) throws {
        let fm = FileManager()
        guard fm.createFile(atPath: fileURL.path, contents: nil) else {
            throw AppearanceError.ioFailed("Failed to create temporary file \(fileURL.lastPathComponent).")
        }
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    private static func atomicRename(from sourceURL: URL, to destinationURL: URL) throws {
        let result: Int32 = sourceURL.withUnsafeFileSystemRepresentation { src in
            destinationURL.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return -1 }
                return Darwin.rename(src, dst)
            }
        }
        if result != 0 {
            let code = errno
            throw AppearanceError.ioFailed("rename(\(destinationURL.lastPathComponent)): \(String(cString: strerror(code)))")
        }
        if let handle = try? FileHandle(forReadingFrom: destinationURL) {
            _ = Darwin.fsync(handle.fileDescriptor)
            try? handle.close()
        }
    }
}

/// Bridges Appearance engines onto Osmium's `BlobStoreProtocol`, `VersionStoreProtocol`,
/// `JournalStoreProtocol`, and optional `TaskCoordinator` asset locks.
struct AppearanceJournalRecorder: Sendable {
    let persistence: AppearancePersistence

    func withLock<T: Sendable>(
        assetID: String,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        if let coordinator = persistence.coordinator {
            return try await coordinator.withAssetLock(for: assetID, operation: operation)
        }
        return try await operation()
    }

    func storeOptionalBlob(_ data: Data?) async throws -> (digest: String?, bytes: Int64) {
        guard let data else { return (nil, 0) }
        let record = try await persistence.blobStore.store(data: data)
        return (record.digest, record.bytes)
    }

    func recordVersion(
        assetID: String,
        primaryRelativePath: String,
        direction: VersionDirection,
        taskID: UUID,
        parentVersionID: UUID? = nil,
        entries: [VersionEntry],
        note: String?,
        pinIfFirst: Bool = false
    ) async throws -> VersionRecord {
        let existing = try await persistence.versionStore.versions(for: assetID)
        let resolvedParent = parentVersionID ?? existing.first?.id
        let pinned = pinIfFirst && existing.isEmpty
        let manifest = VersionManifest(
            versionID: UUID(),
            assetID: assetID,
            parentVersionID: resolvedParent,
            direction: direction,
            taskID: taskID,
            note: note,
            entries: entries
        )
        return try await persistence.versionStore.save(
            manifest: manifest,
            relativePath: primaryRelativePath,
            pinned: pinned
        )
    }

    func createPreparedJournal(
        taskID: UUID,
        assetID: String,
        relativePath: String,
        beforeExisted: Bool,
        beforeDigest: String?,
        beforeBytes: Int64,
        afterExisted: Bool,
        afterDigest: String?,
        afterBytes: Int64,
        backupVersionID: UUID
    ) async throws -> WriteTransactionJournal {
        let journal = WriteTransactionJournal(
            taskID: taskID,
            assetID: assetID,
            relativePath: relativePath,
            phase: .prepared,
            beforeExisted: beforeExisted,
            beforeHash: beforeDigest,
            beforeBytes: beforeBytes,
            afterExisted: afterExisted,
            afterHash: afterDigest,
            afterBytes: afterBytes,
            backupVersionID: backupVersionID,
            backupBlobDigest: beforeDigest,
            targetBlobDigest: afterDigest
        )
        try await persistence.journalStore.save(journal)
        return journal
    }

    func transition(
        _ journal: inout WriteTransactionJournal,
        to phase: TransactionPhase,
        needsManualResolution: Bool? = nil,
        recoveryDiagnosis: RecoveryDiagnosis? = nil,
        errorMessage: String? = nil
    ) async throws {
        journal.phase = phase
        if let needsManualResolution {
            journal.needsManualResolution = needsManualResolution
        }
        if let recoveryDiagnosis {
            journal.recoveryDiagnosis = recoveryDiagnosis
        }
        if let errorMessage {
            journal.errorMessage = errorMessage
        }
        journal.updatedAt = Date()
        try await persistence.journalStore.save(journal)
    }
}
